const request = require('supertest');
const { pool } = require('../src/db/pool');
const { migrate } = require('../src/db/migrate');
const { hashApiKey } = require('../src/auth/tenantAuth');
const app = require('../src/app');

let machineId;
let apiToken = 'test-token-123';

beforeAll(async () => {
  await migrate();
  const tenant = await pool.query(
    `INSERT INTO tenant (name) VALUES ('Delirio/André') RETURNING id`
  );
  const site = await pool.query(
    `INSERT INTO site (tenant_id, name) VALUES ($1, 'Assembleia') RETURNING id`,
    [tenant.rows[0].id]
  );
  const machine = await pool.query(
    `INSERT INTO machine (site_id, hostname, api_token_hash) VALUES ($1, 'AUXILIAR-ASS', $2) RETURNING id`,
    [site.rows[0].id, hashApiKey(apiToken)]
  );
  machineId = machine.rows[0].id;
});

afterAll(async () => {
  await pool.query('DELETE FROM site_blocklist');
  await pool.query('DELETE FROM tenant_api_key');
  await pool.query('DELETE FROM command');
  await pool.query('DELETE FROM ban_event');
  await pool.query('DELETE FROM machine');
  await pool.query('DELETE FROM site');
  await pool.query('DELETE FROM tenant');
  await pool.end();
});

test('rejeita heartbeat sem token válido', async () => {
  const res = await request(app)
    .post('/api/heartbeat')
    .send({ events: [] });
  expect(res.status).toBe(401);
});

test('aceita eventos de ban e devolve comandos pendentes', async () => {
  await pool.query(
    `INSERT INTO command (machine_id, type, ip_address) VALUES ($1, 'unban', '1.2.3.4')`,
    [machineId]
  );

  const res = await request(app)
    .post('/api/heartbeat')
    .set('Authorization', `Bearer ${apiToken}`)
    .send({
      events: [
        { ip_address: '9.9.9.9', reason: 'auto', banned_at: '2026-12-05T10:00:00Z' },
      ],
    });

  expect(res.status).toBe(200);
  expect(res.body.commands).toHaveLength(1);
  expect(res.body.commands[0]).toMatchObject({ type: 'unban', ip_address: '1.2.3.4' });

  const stored = await pool.query(
    `SELECT ip_address FROM ban_event WHERE machine_id = $1`,
    [machineId]
  );
  expect(stored.rows.map((r) => r.ip_address)).toContain('9.9.9.9');
});

test('erro no meio do heartbeat retorna 500 via error middleware, sem vazar detalhes', async () => {
  const res = await request(app)
    .post('/api/heartbeat')
    .set('Authorization', `Bearer ${apiToken}`)
    .send({
      events: [
        // banned_at é NOT NULL no schema — omiti-lo força erro no INSERT
        { ip_address: '8.8.8.8', reason: 'auto' },
      ],
    });

  expect(res.status).toBe(500);
  expect(res.body).toEqual({ error: 'internal error' });
});

test('erro de banco em machineAuth também cai no error middleware (500)', async () => {
  const spy = jest.spyOn(pool, 'query').mockRejectedValueOnce(new Error('db down'));

  const res = await request(app)
    .post('/api/heartbeat')
    .set('Authorization', `Bearer ${apiToken}`)
    .send({ events: [] });

  expect(res.status).toBe(500);
  expect(res.body).toEqual({ error: 'internal error' });

  spy.mockRestore();
});
