const request = require('supertest');
const { pool } = require('../src/db/pool');
const { migrate } = require('../src/db/migrate');
const { hashApiKey } = require('../src/auth/tenantAuth');
const { validateBlocklist, normalizePublicIp, blocklistVersion } = require('../src/blocklist/ipValidation');
const app = require('../src/app');

const API_KEY = 'ipbt_test-key-abc';
const OTHER_TENANT_KEY = 'ipbt_other-tenant-key';
const MACHINE_TOKEN = 'machine-token-bl';
let machineId;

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
  const tenant = await pool.query(`INSERT INTO tenant (name) VALUES ('Delirio') RETURNING id`);
  const other = await pool.query(`INSERT INTO tenant (name) VALUES ('Outro') RETURNING id`);
  const site = await pool.query(
    `INSERT INTO site (tenant_id, name, site_key) VALUES ($1, 'Escritorio', 'escritorio_central') RETURNING id`,
    [tenant.rows[0].id]
  );
  await pool.query(
    `INSERT INTO site (tenant_id, name, site_key) VALUES ($1, 'Loja do outro', 'loja_outro')`,
    [other.rows[0].id]
  );
  await pool.query(
    `INSERT INTO tenant_api_key (tenant_id, key_hash) VALUES ($1, $2), ($3, $4)`,
    [tenant.rows[0].id, hashApiKey(API_KEY), other.rows[0].id, hashApiKey(OTHER_TENANT_KEY)]
  );
  const machine = await pool.query(
    `INSERT INTO machine (site_id, hostname, api_token_hash) VALUES ($1, 'BRUNO-TEST', $2) RETURNING id`,
    [site.rows[0].id, hashApiKey(MACHINE_TOKEN)]
  );
  machineId = machine.rows[0].id;
});

afterAll(async () => {
  await cleanup();
  await pool.end();
});

function putList(ips, key = API_KEY, site = 'escritorio_central') {
  return request(app)
    .put(`/api/sites/${site}/blocklist`)
    .set('Authorization', `Bearer ${key}`)
    .send({ ips });
}

function heartbeat(body) {
  return request(app)
    .post('/api/heartbeat')
    .set('Authorization', `Bearer ${MACHINE_TOKEN}`)
    .send(body);
}

describe('validacao de IP', () => {
  test.each([
    ['8.8.8.8', '8.8.8.8'],
    [' 45.33.1.2 ', '45.33.1.2'],
    ['2606:4700:4700::1111', '2606:4700:4700::1111'],
  ])('aceita IP publico %s', (input, expected) => {
    expect(normalizePublicIp(input)).toBe(expected);
  });

  test.each([
    '10.0.0.5', '192.168.1.10', '172.16.0.1', '127.0.0.1', '169.254.1.1', '100.64.0.1',
    '192.0.2.10', '198.51.100.1', '203.0.113.7', '224.0.0.1', '0.0.0.0', '255.255.255.255',
    '::1', 'fe80::1', 'fd00::1', '2001:db8::1', '1.2.3.0/24', 'example.com', '', 42, null,
  ])('recusa %p', (input) => {
    expect(normalizePublicIp(input)).toBeNull();
  });

  test('ordena e remove repeticao; versao igual pra mesma lista em outra ordem', () => {
    const a = validateBlocklist(['8.8.8.8', '1.1.1.1', '8.8.8.8']);
    const b = validateBlocklist(['1.1.1.1', '8.8.8.8']);
    expect(a.ips).toEqual(['1.1.1.1', '8.8.8.8']);
    expect(blocklistVersion(a.ips)).toBe(blocklistVersion(b.ips));
  });

  test('recusa lista que nao e array', () => {
    expect(validateBlocklist('8.8.8.8').error).toBeDefined();
  });
});

describe('PUT /api/sites/:key/blocklist', () => {
  test('sem chave ou chave errada: 401', async () => {
    const noKey = await request(app).put('/api/sites/escritorio_central/blocklist').send({ ips: [] });
    expect(noKey.status).toBe(401);
    const wrong = await putList(['8.8.8.8'], 'ipbt_errada');
    expect(wrong.status).toBe(401);
    expect(wrong.body).toEqual({ error: 'unauthorized' });
  });

  test('token de maquina nao serve como chave de tenant', async () => {
    const res = await putList(['8.8.8.8'], MACHINE_TOKEN);
    expect(res.status).toBe(401);
  });

  test('chave revogada: 401', async () => {
    const t = await pool.query(`SELECT id FROM tenant WHERE name = 'Delirio'`);
    await pool.query(
      `INSERT INTO tenant_api_key (tenant_id, key_hash, revoked_at) VALUES ($1, $2, now())`,
      [t.rows[0].id, hashApiKey('ipbt_revogada')]
    );
    const res = await putList(['8.8.8.8'], 'ipbt_revogada');
    expect(res.status).toBe(401);
  });

  test('loja de outro tenant: 404 (nao vaza que existe)', async () => {
    const res = await putList(['8.8.8.8'], API_KEY, 'loja_outro');
    expect(res.status).toBe(404);
  });

  test('IP reservado/CIDR na lista: descartado e devolvido em rejected, o resto gravado', async () => {
    const res = await putList(['8.8.8.8', '192.168.0.10', '0.0.0.0/0']);
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ count: 1, rejectedCount: 2, rejected: ['192.168.0.10', '0.0.0.0/0'] });
    const rows = await pool.query('SELECT ips FROM site_blocklist');
    expect(rows.rows[0].ips).toEqual(['8.8.8.8']);
  });

  test('ips que nao e lista: 400', async () => {
    const res = await request(app)
      .put('/api/sites/escritorio_central/blocklist')
      .set('Authorization', `Bearer ${API_KEY}`)
      .send({ ips: '8.8.8.8' });
    expect(res.status).toBe(400);
  });

  test('corpo acima de 1MB: 413 (nao 500)', async () => {
    const res = await request(app)
      .put('/api/sites/escritorio_central/blocklist')
      .set('Authorization', `Bearer ${API_KEY}`)
      .set('Content-Type', 'application/json')
      .send(JSON.stringify({ ips: ['x'.repeat(1100000)] }));
    expect(res.status).toBe(413);
  });

  test('sem chave: 401 antes de ler o corpo', async () => {
    const res = await request(app)
      .put('/api/sites/escritorio_central/blocklist')
      .set('Content-Type', 'application/json')
      .send('{nao e json');
    expect(res.status).toBe(401);
  });

  test('grava lista, e repetir a mesma lista nao cria versao nova', async () => {
    const first = await putList(['9.9.9.9', '8.8.8.8']);
    expect(first.status).toBe(200);
    expect(first.body).toMatchObject({ count: 2, changed: true });

    const again = await putList(['8.8.8.8', '9.9.9.9', '9.9.9.9']);
    expect(again.status).toBe(200);
    expect(again.body).toMatchObject({ version: first.body.version, changed: false });
  });

  test('aceita lista grande (2.560 IPs) acima do limite padrao de 100KB', async () => {
    const ips = [];
    for (let i = 0; ips.length < 2560; i++) ips.push(`45.${Math.floor(i / 250)}.${i % 250}.${(i % 200) + 1}`);
    const res = await putList(ips);
    expect(res.status).toBe(200);
    expect(res.body.count).toBe(2560);
  });
});

describe('heartbeat entrega a lista', () => {
  test('Companion antigo (sem blocklist_version) nao recebe lista', async () => {
    const res = await heartbeat({ events: [] });
    expect(res.status).toBe(200);
    expect(res.body.blocklist).toBeUndefined();
  });

  test('versao diferente: recebe lista; versao igual: nao recebe; GET mostra aplicada', async () => {
    const put = await putList(['8.8.8.8', '1.1.1.1']);
    const version = put.body.version;

    const first = await heartbeat({ events: [], blocklist_version: null });
    expect(first.body.blocklist).toEqual({ version, ips: ['1.1.1.1', '8.8.8.8'] });

    const second = await heartbeat({ events: [], blocklist_version: version });
    expect(second.body.blocklist).toBeUndefined();

    const m = await pool.query('SELECT blocklist_version, blocklist_applied_at FROM machine WHERE id = $1', [machineId]);
    expect(m.rows[0].blocklist_version).toBe(version);
    expect(m.rows[0].blocklist_applied_at).not.toBeNull();

    const status = await request(app)
      .get('/api/sites/escritorio_central/blocklist')
      .set('Authorization', `Bearer ${API_KEY}`);
    expect(status.status).toBe(200);
    expect(status.body).toMatchObject({ version, count: 2 });
    expect(status.body.machines).toEqual([
      expect.objectContaining({ hostname: 'BRUNO-TEST', externalId: null, applied: true }),
    ]);
  });

  test('GET devolve o externalId de cada maquina (cliente casa pelo proprio id)', async () => {
    const ext = '3e24ef14-1b14-4be3-b876-8b794be6a3c3';
    await pool.query('UPDATE machine SET external_id = $1 WHERE id = $2', [ext, machineId]);
    try {
      const status = await request(app)
        .get('/api/sites/escritorio_central/blocklist')
        .set('Authorization', `Bearer ${API_KEY}`);
      expect(status.status).toBe(200);
      expect(status.body.machines).toEqual([
        expect.objectContaining({ hostname: 'BRUNO-TEST', externalId: ext }),
      ]);
      expect(status.body.machines[0]).toHaveProperty('lastHeartbeatAt');
    } finally {
      await pool.query('UPDATE machine SET external_id = NULL WHERE id = $1', [machineId]);
    }
  });

  test('lista vazia tambem e entregue (limpa a Blacklist na maquina)', async () => {
    const put = await putList([]);
    const res = await heartbeat({ events: [], blocklist_version: 'versao-antiga' });
    expect(res.body.blocklist).toEqual({ version: put.body.version, ips: [] });
  });
});
