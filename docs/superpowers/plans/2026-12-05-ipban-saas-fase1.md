# IPBan SaaS — Fase 1 (Frota Interna) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fazer um ban real do IPBan (fork em `F:\RichClub\ipban-saas`) numa máquina aparecer no
dashboard de um servidor central novo, e um comando de unban disparado por esse servidor central
ser aplicado de volta na máquina — fechando o ciclo descrito no plano de validação da spec.

**Architecture:** Companion Agent (.NET worker service) roda ao lado do IPBan na mesma máquina,
lê o banco `ipban.sqlite` que o próprio IPBan já mantém (tabela `IPAddresses`, coluna `BanDate`)
pra detectar bans novos, reporta num heartbeat HTTPS periódico pro Servidor Central (Node.js +
Express + Postgres), e aplica comandos pendentes (unban) escrevendo no `unban.txt` que o IPBan já
observa nativamente (mecanismo documentado em `IPBanCore/Core/IPBan/IPBanService_Fields.cs:277`
e `IPBanCore/Core/Utility/CommandLineProcessor.cs:184-206`). Nenhuma mudança no core do IPBan.

**Tech Stack:** Node.js 20 + Express + `pg` (Postgres) + Jest/Supertest no Servidor Central;
.NET 9 Worker Service (C#) + `Microsoft.Data.Sqlite` + xUnit no Companion Agent.

---

## Pré-requisitos do ambiente

- Postgres local ou acessível, com uma connection string em `DATABASE_URL` (ex:
  `postgres://postgres:postgres@localhost:5432/ipban_saas`). Pra dev, instalar Postgres local
  (ex: `scoop install postgresql` ou Docker Desktop com `docker run -p 5432:5432 -e
  POSTGRES_PASSWORD=postgres postgres:16`) antes do Task 1.
- Node.js 20+ e .NET 9 SDK (já requerido pelo IPBan em si, ver `README.md`).

---

### Task 1: Servidor Central — projeto Node.js + schema Postgres

**Files:**
- Create: `central-server/package.json`
- Create: `central-server/src/db/pool.js`
- Create: `central-server/src/db/migrate.js`
- Create: `central-server/src/db/migrations/001_init.sql`
- Test: `central-server/test/migrate.test.js`

- [ ] **Step 1: Criar `package.json`**

```json
{
  "name": "ipban-saas-central-server",
  "version": "0.1.0",
  "private": true,
  "type": "commonjs",
  "scripts": {
    "migrate": "node src/db/migrate.js",
    "test": "jest",
    "start": "node src/app.js"
  },
  "dependencies": {
    "express": "^4.19.2",
    "pg": "^8.12.0"
  },
  "devDependencies": {
    "jest": "^29.7.0",
    "supertest": "^7.0.0"
  }
}
```

- [ ] **Step 2: Instalar dependências**

Run: `cd central-server && npm install`
Expected: `node_modules/` criado, sem erro.

- [ ] **Step 3: Criar `src/db/pool.js`**

```js
const { Pool } = require('pg');

const pool = new Pool({
  connectionString: process.env.DATABASE_URL,
});

module.exports = { pool };
```

- [ ] **Step 4: Criar a migration SQL `src/db/migrations/001_init.sql`**

```sql
CREATE TABLE IF NOT EXISTS tenant (
  id SERIAL PRIMARY KEY,
  name TEXT NOT NULL,
  plan TEXT NOT NULL DEFAULT 'internal',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS site (
  id SERIAL PRIMARY KEY,
  tenant_id INTEGER NOT NULL REFERENCES tenant(id),
  name TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS machine (
  id SERIAL PRIMARY KEY,
  site_id INTEGER NOT NULL REFERENCES site(id),
  hostname TEXT NOT NULL UNIQUE,
  api_token TEXT NOT NULL UNIQUE,
  agent_version TEXT,
  last_heartbeat_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS ban_event (
  id SERIAL PRIMARY KEY,
  machine_id INTEGER NOT NULL REFERENCES machine(id),
  ip_address TEXT NOT NULL,
  reason TEXT NOT NULL DEFAULT 'auto',
  banned_at TIMESTAMPTZ NOT NULL,
  reported_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS command (
  id SERIAL PRIMARY KEY,
  machine_id INTEGER NOT NULL REFERENCES machine(id),
  type TEXT NOT NULL CHECK (type IN ('ban', 'unban')),
  ip_address TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'applied', 'failed')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  applied_at TIMESTAMPTZ
);
```

- [ ] **Step 5: Criar o runner de migration `src/db/migrate.js`**

```js
const fs = require('fs');
const path = require('path');
const { pool } = require('./pool');

async function migrate() {
  const sql = fs.readFileSync(
    path.join(__dirname, 'migrations', '001_init.sql'),
    'utf8'
  );
  await pool.query(sql);
}

if (require.main === module) {
  migrate()
    .then(() => {
      console.log('migration ok');
      return pool.end();
    })
    .catch((err) => {
      console.error(err);
      process.exit(1);
    });
}

module.exports = { migrate };
```

- [ ] **Step 6: Escrever o teste `central-server/test/migrate.test.js`**

```js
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
```

- [ ] **Step 7: Rodar o teste**

Run: `cd central-server && DATABASE_URL=postgres://postgres:postgres@localhost:5432/ipban_saas npx jest test/migrate.test.js`
Expected: `PASS` — 1 teste passando.

- [ ] **Step 8: Commit**

```bash
git add central-server/package.json central-server/package-lock.json central-server/src/db central-server/test/migrate.test.js
git commit -m "feat(central-server): schema inicial (tenant/site/machine/ban_event/command)"
```

---

### Task 2: Servidor Central — endpoint de heartbeat

**Files:**
- Create: `central-server/src/app.js`
- Create: `central-server/src/routes/heartbeat.js`
- Create: `central-server/src/auth/machineAuth.js`
- Test: `central-server/test/heartbeat.test.js`

- [ ] **Step 1: Escrever o teste `central-server/test/heartbeat.test.js` (vai falhar — `app` não existe ainda)**

```js
const request = require('supertest');
const { pool } = require('../src/db/pool');
const { migrate } = require('../src/db/migrate');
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
    `INSERT INTO machine (site_id, hostname, api_token) VALUES ($1, 'AUXILIAR-ASS', $2) RETURNING id`,
    [site.rows[0].id, apiToken]
  );
  machineId = machine.rows[0].id;
});

afterAll(async () => {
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
```

- [ ] **Step 2: Rodar o teste pra confirmar que falha**

Run: `cd central-server && DATABASE_URL=postgres://postgres:postgres@localhost:5432/ipban_saas npx jest test/heartbeat.test.js`
Expected: FAIL com `Cannot find module '../src/app'`

- [ ] **Step 3: Criar `src/auth/machineAuth.js`**

```js
const { pool } = require('../db/pool');

async function machineAuth(req, res, next) {
  const header = req.headers.authorization || '';
  const token = header.startsWith('Bearer ') ? header.slice(7) : null;
  if (!token) {
    return res.status(401).json({ error: 'missing token' });
  }

  const { rows } = await pool.query(
    'SELECT id FROM machine WHERE api_token = $1',
    [token]
  );
  if (rows.length === 0) {
    return res.status(401).json({ error: 'invalid token' });
  }

  req.machineId = rows[0].id;
  next();
}

module.exports = { machineAuth };
```

- [ ] **Step 4: Criar `src/routes/heartbeat.js`**

```js
const express = require('express');
const { pool } = require('../db/pool');
const { machineAuth } = require('../auth/machineAuth');

const router = express.Router();

router.post('/', machineAuth, async (req, res) => {
  const { events = [] } = req.body;
  const machineId = req.machineId;

  for (const event of events) {
    await pool.query(
      `INSERT INTO ban_event (machine_id, ip_address, reason, banned_at)
       VALUES ($1, $2, $3, $4)`,
      [machineId, event.ip_address, event.reason || 'auto', event.banned_at]
    );
  }

  await pool.query(
    `UPDATE machine SET last_heartbeat_at = now() WHERE id = $1`,
    [machineId]
  );

  const pending = await pool.query(
    `SELECT id, type, ip_address FROM command
     WHERE machine_id = $1 AND status = 'pending'`,
    [machineId]
  );

  if (pending.rows.length > 0) {
    await pool.query(
      `UPDATE command SET status = 'applied', applied_at = now()
       WHERE id = ANY($1::int[])`,
      [pending.rows.map((r) => r.id)]
    );
  }

  res.json({
    commands: pending.rows.map((r) => ({ type: r.type, ip_address: r.ip_address })),
  });
});

module.exports = router;
```

> Nota: marcar o comando como `applied` já no momento em que ele é entregue no heartbeat é
> otimista (assume que o Companion Agent vai aplicar com sucesso). É aceitável pra Fase 1 — o
> dashboard mostra "aplicado" e qualquer falha real aparece como um novo ban/estado divergente no
> próximo heartbeat. Revisitar se isso causar confusão no uso real.

- [ ] **Step 5: Criar `src/app.js`**

```js
const express = require('express');
const heartbeatRouter = require('./routes/heartbeat');

const app = express();
app.use(express.json());
app.use('/api/heartbeat', heartbeatRouter);

module.exports = app;
```

- [ ] **Step 6: Rodar o teste de novo**

Run: `cd central-server && DATABASE_URL=postgres://postgres:postgres@localhost:5432/ipban_saas npx jest test/heartbeat.test.js`
Expected: `PASS` — 2 testes passando.

- [ ] **Step 7: Criar o entrypoint real do servidor**

Modify: `central-server/package.json` já tem `"start": "node src/app.js"` — adicionar `app.listen`.

Em `src/app.js`, no final do arquivo, antes do `module.exports`:

```js
if (require.main === module) {
  const port = process.env.PORT || 3000;
  app.listen(port, () => console.log(`central-server ouvindo na porta ${port}`));
}
```

- [ ] **Step 8: Commit**

```bash
git add central-server/src/app.js central-server/src/routes central-server/src/auth central-server/test/heartbeat.test.js
git commit -m "feat(central-server): endpoint de heartbeat (eventos de ban + comandos pendentes)"
```

---

### Task 3: Servidor Central — seed da frota real (10 lojas)

**Files:**
- Create: `central-server/scripts/seed.js`

- [ ] **Step 1: Criar `scripts/seed.js`**

```js
const { pool } = require('../src/db/pool');
const crypto = require('crypto');

const SITES = [
  'Assembleia', 'Tijuca', 'Plaza', 'Barra', 'Niteroi',
  'Shopping1', 'Shopping2', 'Shopping3', 'Shopping4', 'Shopping5',
];

async function seed() {
  const tenant = await pool.query(
    `INSERT INTO tenant (name) VALUES ('Delirio/André')
     ON CONFLICT DO NOTHING RETURNING id`
  );
  const tenantId = tenant.rows[0]
    ? tenant.rows[0].id
    : (await pool.query(`SELECT id FROM tenant WHERE name = 'Delirio/André'`)).rows[0].id;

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
    .then(() => pool.end())
    .catch((err) => {
      console.error(err);
      process.exit(1);
    });
}

module.exports = { seed };
```

> Nota: nomes de site aqui são placeholders genéricos — trocar pelos nomes reais das 10 lojas do
> Delirio Manager (os mesmos usados no módulo Bloqueio de IPs/pfSense) antes de rodar em
> produção. `machine` (hostname + api_token) é cadastrada manualmente por máquina real no Task 6,
> não neste seed — token de API não deve nascer previsível/gerado em lote sem revisão.

- [ ] **Step 2: Rodar o seed**

Run: `cd central-server && DATABASE_URL=postgres://postgres:postgres@localhost:5432/ipban_saas node scripts/seed.js`
Expected: lista de `site criado: ...` impressa, sem erro.

- [ ] **Step 3: Commit**

```bash
git add central-server/scripts/seed.js
git commit -m "feat(central-server): seed do tenant Delirio/André e das 10 lojas"
```

---

### Task 4: Companion Agent — projeto .NET + leitura do `ipban.sqlite`

**Files:**
- Create: `CompanionAgent/CompanionAgent.csproj`
- Create: `CompanionAgent/BanWatcher.cs`
- Test: `CompanionAgent.Tests/CompanionAgent.Tests.csproj`
- Test: `CompanionAgent.Tests/BanWatcherTests.cs`

- [ ] **Step 1: Criar `CompanionAgent/CompanionAgent.csproj`**

```xml
<Project Sdk="Microsoft.NET.Sdk.Worker">
  <PropertyGroup>
    <TargetFramework>net9.0</TargetFramework>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <RootNamespace>CompanionAgent</RootNamespace>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Microsoft.Data.Sqlite" Version="9.0.0" />
    <PackageReference Include="Microsoft.Extensions.Hosting" Version="9.0.0" />
  </ItemGroup>
</Project>
```

- [ ] **Step 2: Criar o projeto de teste `CompanionAgent.Tests/CompanionAgent.Tests.csproj`**

```xml
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net9.0</TargetFramework>
    <Nullable>enable</Nullable>
    <IsPackable>false</IsPackable>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Microsoft.NET.Test.Sdk" Version="17.11.1" />
    <PackageReference Include="xunit" Version="2.9.2" />
    <PackageReference Include="xunit.runner.visualstudio" Version="2.8.2" />
    <PackageReference Include="Microsoft.Data.Sqlite" Version="9.0.0" />
  </ItemGroup>
  <ItemGroup>
    <ProjectReference Include="..\CompanionAgent\CompanionAgent.csproj" />
  </ItemGroup>
</Project>
```

- [ ] **Step 3: Escrever o teste que falha, `CompanionAgent.Tests/BanWatcherTests.cs`**

```csharp
using Microsoft.Data.Sqlite;
using CompanionAgent;
using Xunit;

namespace CompanionAgent.Tests;

public class BanWatcherTests
{
    private static string CreateFakeIpBanDb()
    {
        var path = Path.Combine(Path.GetTempPath(), $"ipban-test-{Guid.NewGuid()}.sqlite");
        using var connection = new SqliteConnection($"Data Source={path}");
        connection.Open();
        var create = connection.CreateCommand();
        create.CommandText = @"
            CREATE TABLE IPAddresses (
                IPAddress VARBINARY(16) NOT NULL,
                IPAddressText VARCHAR(64) NOT NULL,
                LastFailedLogin BIGINT NOT NULL,
                FailedLoginCount BIGINT NOT NULL,
                BanDate BIGINT NULL,
                PRIMARY KEY (IPAddress)
            )";
        create.ExecuteNonQuery();

        var insert = connection.CreateCommand();
        insert.CommandText = @"
            INSERT INTO IPAddresses (IPAddress, IPAddressText, LastFailedLogin, FailedLoginCount, BanDate)
            VALUES (x'01020304', '1.2.3.4', 1000, 5, 1733400000),
                   (x'05060708', '5.6.7.8', 1000, 2, NULL)";
        insert.ExecuteNonQuery();

        return path;
    }

    [Fact]
    public void GetBansSince_RetornaSoIpsComBanDatePreenchido()
    {
        var dbPath = CreateFakeIpBanDb();
        var watcher = new BanWatcher(dbPath);

        var bans = watcher.GetBansSince(0);

        Assert.Single(bans);
        Assert.Equal("1.2.3.4", bans[0].IpAddress);

        File.Delete(dbPath);
    }

    [Fact]
    public void GetBansSince_IgnoraBansAnterioresAoCursor()
    {
        var dbPath = CreateFakeIpBanDb();
        var watcher = new BanWatcher(dbPath);

        var bans = watcher.GetBansSince(1733400000);

        Assert.Empty(bans);

        File.Delete(dbPath);
    }
}
```

- [ ] **Step 4: Rodar o teste pra confirmar que falha**

Run: `cd CompanionAgent.Tests && dotnet test`
Expected: FAIL com `The type or namespace name 'BanWatcher' could not be found`

- [ ] **Step 5: Implementar `CompanionAgent/BanWatcher.cs`**

```csharp
using Microsoft.Data.Sqlite;

namespace CompanionAgent;

public record BanRecord(string IpAddress, long BanDateUnix);

public class BanWatcher(string dbPath)
{
    public List<BanRecord> GetBansSince(long cursorUnix)
    {
        var result = new List<BanRecord>();

        using var connection = new SqliteConnection($"Data Source={dbPath};Mode=ReadOnly");
        connection.Open();

        var command = connection.CreateCommand();
        command.CommandText = @"
            SELECT IPAddressText, BanDate FROM IPAddresses
            WHERE BanDate IS NOT NULL AND BanDate > $cursor
            ORDER BY BanDate ASC";
        command.Parameters.AddWithValue("$cursor", cursorUnix);

        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            result.Add(new BanRecord(reader.GetString(0), reader.GetInt64(1)));
        }

        return result;
    }
}
```

- [ ] **Step 6: Rodar o teste de novo**

Run: `cd CompanionAgent.Tests && dotnet test`
Expected: `Passed! - Failed: 0, Passed: 2`

- [ ] **Step 7: Commit**

```bash
git add CompanionAgent/CompanionAgent.csproj CompanionAgent/BanWatcher.cs CompanionAgent.Tests
git commit -m "feat(companion-agent): BanWatcher lê bans novos do ipban.sqlite"
```

---

### Task 5: Companion Agent — heartbeat HTTP + aplicação de comandos (`unban.txt`)

**Files:**
- Create: `CompanionAgent/HeartbeatClient.cs`
- Create: `CompanionAgent/CommandApplier.cs`
- Test: `CompanionAgent.Tests/CommandApplierTests.cs`

- [ ] **Step 1: Escrever o teste que falha, `CompanionAgent.Tests/CommandApplierTests.cs`**

```csharp
using CompanionAgent;
using Xunit;

namespace CompanionAgent.Tests;

public class CommandApplierTests
{
    [Fact]
    public void ApplyUnban_AdicionaIpNoUnbanTxt()
    {
        var dir = Path.Combine(Path.GetTempPath(), $"companion-test-{Guid.NewGuid()}");
        Directory.CreateDirectory(dir);
        var applier = new CommandApplier(dir);

        applier.ApplyUnban("1.2.3.4");

        var unbanPath = Path.Combine(dir, "unban.txt");
        Assert.True(File.Exists(unbanPath));
        Assert.Contains("1.2.3.4", File.ReadAllLines(unbanPath));

        Directory.Delete(dir, recursive: true);
    }

    [Fact]
    public void ApplyUnban_NaoDuplicaIpJaPresente()
    {
        var dir = Path.Combine(Path.GetTempPath(), $"companion-test-{Guid.NewGuid()}");
        Directory.CreateDirectory(dir);
        var applier = new CommandApplier(dir);

        applier.ApplyUnban("1.2.3.4");
        applier.ApplyUnban("1.2.3.4");

        var lines = File.ReadAllLines(Path.Combine(dir, "unban.txt"));
        Assert.Equal(1, lines.Count(l => l == "1.2.3.4"));

        Directory.Delete(dir, recursive: true);
    }
}
```

- [ ] **Step 2: Rodar o teste pra confirmar que falha**

Run: `cd CompanionAgent.Tests && dotnet test`
Expected: FAIL com `The type or namespace name 'CommandApplier' could not be found`

- [ ] **Step 3: Implementar `CompanionAgent/CommandApplier.cs`**

```csharp
namespace CompanionAgent;

public class CommandApplier(string ipBanDirectory)
{
    public void ApplyUnban(string ipAddress) => AppendUnique("unban.txt", ipAddress);

    public void ApplyBan(string ipAddress) => AppendUnique("ban.txt", ipAddress);

    private void AppendUnique(string fileName, string ipAddress)
    {
        var path = Path.Combine(ipBanDirectory, fileName);
        var existing = File.Exists(path)
            ? File.ReadAllLines(path).ToHashSet()
            : [];

        if (existing.Contains(ipAddress))
        {
            return;
        }

        File.AppendAllLines(path, [ipAddress]);
    }
}
```

- [ ] **Step 4: Rodar o teste de novo**

Run: `cd CompanionAgent.Tests && dotnet test`
Expected: `Passed! - Failed: 0, Passed: 4`

- [ ] **Step 5: Implementar `CompanionAgent/HeartbeatClient.cs`** (sem teste unitário — faz I/O de
  rede real; validado no Task 6 fim-a-fim)

```csharp
using System.Net.Http.Json;
using System.Text.Json.Serialization;

namespace CompanionAgent;

// Nomes de propriedade JSON em snake_case pra bater exatamente com o que o
// central-server (Node/Express) envia e espera — sem isso, PascalCase (C#
// default) não casa com "ip_address"/"type" e a desserialização falha silenciosamente
// (Commands fica sempre vazio).
public record CommandDto(
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("ip_address")] string IpAddress);

public record HeartbeatResponse(
    [property: JsonPropertyName("commands")] List<CommandDto> Commands);

public record BanEventDto(
    [property: JsonPropertyName("ip_address")] string IpAddress,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("banned_at")] DateTimeOffset BannedAt);

public class HeartbeatClient(HttpClient httpClient, string apiToken)
{
    public async Task<HeartbeatResponse> SendAsync(IEnumerable<BanEventDto> events)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, "/api/heartbeat");
        request.Headers.Authorization = new("Bearer", apiToken);
        request.Content = JsonContent.Create(new { events });

        using var response = await httpClient.SendAsync(request);
        response.EnsureSuccessStatusCode();

        var result = await response.Content.ReadFromJsonAsync<HeartbeatResponse>();
        return result ?? new HeartbeatResponse([]);
    }
}
```

- [ ] **Step 6: Commit**

```bash
git add CompanionAgent/HeartbeatClient.cs CompanionAgent/CommandApplier.cs CompanionAgent.Tests/CommandApplierTests.cs
git commit -m "feat(companion-agent): HeartbeatClient + CommandApplier (unban.txt/ban.txt)"
```

---

### Task 6: Companion Agent — loop principal (Worker) e validação fim-a-fim numa máquina real

**Files:**
- Create: `CompanionAgent/Worker.cs`
- Modify: `CompanionAgent/CompanionAgent.csproj` (adicionar `Program.cs` implícito do template Worker)
- Create: `CompanionAgent/Program.cs`
- Create: `CompanionAgent/appsettings.json`

- [ ] **Step 1: Criar `CompanionAgent/appsettings.json`**

```json
{
  "CompanionAgent": {
    "IpBanDirectory": "C:\\Program Files\\IPBan",
    "IpBanSqlitePath": "C:\\Program Files\\IPBan\\ipban.sqlite",
    "CentralServerBaseUrl": "https://ipban-central.exemplo.com",
    "ApiToken": "",
    "HeartbeatIntervalSeconds": 30
  }
}
```

> `ApiToken` fica vazio no arquivo versionado — cada máquina recebe o seu próprio token (gerado
> no cadastro do `machine` no banco central, Task 3) via variável de ambiente
> `COMPANIONAGENT_APITOKEN` no deploy real, nunca comitado.

- [ ] **Step 2: Implementar `CompanionAgent/Worker.cs`**

```csharp
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace CompanionAgent;

public class Worker(
    ILogger<Worker> logger,
    IConfiguration configuration,
    HeartbeatClient heartbeatClient,
    BanWatcher banWatcher,
    CommandApplier commandApplier
) : BackgroundService
{
    private long _cursor = 0;

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var intervalSeconds = configuration.GetValue("CompanionAgent:HeartbeatIntervalSeconds", 30);

        while (!stoppingToken.IsCancellationRequested)
        {
            try
            {
                var newBans = banWatcher.GetBansSince(_cursor);
                var events = newBans.Select(b => new BanEventDto(
                    b.IpAddress, "auto", DateTimeOffset.FromUnixTimeSeconds(b.BanDateUnix)
                ));

                var response = await heartbeatClient.SendAsync(events);

                foreach (var command in response.Commands)
                {
                    if (command.Type == "unban")
                    {
                        commandApplier.ApplyUnban(command.IpAddress);
                    }
                    else if (command.Type == "ban")
                    {
                        commandApplier.ApplyBan(command.IpAddress);
                    }
                }

                if (newBans.Count > 0)
                {
                    _cursor = newBans.Max(b => b.BanDateUnix);
                }

                logger.LogInformation(
                    "heartbeat ok: {BansReportados} bans reportados, {ComandosRecebidos} comandos recebidos",
                    newBans.Count, response.Commands.Count
                );
            }
            catch (Exception ex)
            {
                logger.LogError(ex, "falha no heartbeat — IPBan continua protegendo local independente disso");
            }

            await Task.Delay(TimeSpan.FromSeconds(intervalSeconds), stoppingToken);
        }
    }
}
```

- [ ] **Step 3: Implementar `CompanionAgent/Program.cs`**

```csharp
using CompanionAgent;

var builder = Host.CreateApplicationBuilder(args);

builder.Services.AddHttpClient<HeartbeatClient>((sp, client) =>
{
    var baseUrl = builder.Configuration["CompanionAgent:CentralServerBaseUrl"]
        ?? throw new InvalidOperationException("CompanionAgent:CentralServerBaseUrl não configurado");
    client.BaseAddress = new Uri(baseUrl);
});

builder.Services.AddSingleton(sp =>
{
    // sp.GetRequiredService<HttpClient>() (sem nome) resolve um client DIFERENTE do que
    // AddHttpClient<HeartbeatClient>() registrou com BaseAddress — bug real achado na revisão
    // holística final, reproduzido ao vivo (toda chamada lançava InvalidOperationException).
    // Usar o client NOMEADO via IHttpClientFactory:
    var httpClient = sp.GetRequiredService<IHttpClientFactory>().CreateClient(nameof(HeartbeatClient));
    var apiToken = Environment.GetEnvironmentVariable("COMPANIONAGENT_APITOKEN")
        ?? builder.Configuration["CompanionAgent:ApiToken"]
        ?? throw new InvalidOperationException("ApiToken não configurado");
    return new HeartbeatClient(httpClient, apiToken);
});

builder.Services.AddSingleton(sp =>
{
    var path = builder.Configuration["CompanionAgent:IpBanSqlitePath"]
        ?? throw new InvalidOperationException("IpBanSqlitePath não configurado");
    return new BanWatcher(path);
});

builder.Services.AddSingleton(sp =>
{
    var dir = builder.Configuration["CompanionAgent:IpBanDirectory"]
        ?? throw new InvalidOperationException("IpBanDirectory não configurado");
    return new CommandApplier(dir);
});

builder.Services.AddHostedService<Worker>();

var host = builder.Build();
host.Run();
```

- [ ] **Step 4: Build local**

Run: `cd CompanionAgent && dotnet build`
Expected: `Build succeeded.`

- [ ] **Step 5: Rodar toda a suíte de testes do Companion Agent**

Run: `cd CompanionAgent.Tests && dotnet test`
Expected: `Passed! - Failed: 0, Passed: 4`

- [ ] **Step 6: Commit**

```bash
git add CompanionAgent/Worker.cs CompanionAgent/Program.cs CompanionAgent/appsettings.json
git commit -m "feat(companion-agent): loop principal do Worker (heartbeat + aplicação de comandos)"
```

- [x] **Step 7a: Round-trip real local (feito nesta sessão, 05/12/2026)** — central-server real
  (Postgres real) + CompanionAgent real (ipban.sqlite fake com 1 ban real) rodando fora de
  qualquer mock, em `localhost`: heartbeat 200, ban reportado e persistido em `ban_event`,
  `last_heartbeat_at` atualizado, 4 heartbeats consecutivos sem exceção. Confirma que o fix do DI
  (acima) resolve o bug de verdade, não só no `dotnet build`. Isso NÃO substitui o Step 7 abaixo
  (máquina BOH real, IPBan de verdade, comando de unban de ponta a ponta) — ainda pendente.

- [ ] **Step 7: Validação fim-a-fim numa máquina real (BOH-first, igual ao padrão do Delirio Manager)**

Sem código — passo manual, igual ao "Plano de validação" da spec:

1. Subir o `central-server` (`npm run migrate && npm run start`, com `DATABASE_URL` real) numa
   máquina acessível pela loja escolhida (ainda não precisa ser a VM Azure definitiva — pode ser
   localmente pra este teste).
2. Rodar `node scripts/seed.js` e, via `psql`, inserir manualmente 1 `machine` de teste
   apontando pra uma loja BOH real, anotando o `api_token` gerado.
3. Publicar o Companion Agent (`dotnet publish CompanionAgent -c Release`) e copiar o binário +
   `appsettings.json` (com `CentralServerBaseUrl` apontando pro central-server do passo 1) pra
   essa máquina BOH, definindo `COMPANIONAGENT_APITOKEN` como variável de ambiente do processo.
4. Rodar o Companion Agent manualmente (`dotnet CompanionAgent.dll`) nessa máquina, com o IPBan
   já instalado e rodando.
5. Forçar um ban real (tentativa de login RDP falha repetida, ou `ipban ban <ip-de-teste>` via
   CLI do próprio IPBan) e confirmar via `psql` que uma linha nova aparece em `ban_event` dentro
   do intervalo de heartbeat (30s).
6. Inserir manualmente uma linha em `command` (`type='unban'`, o IP banido no passo 5) e
   confirmar que, no heartbeat seguinte, o IP some do `ban.txt`/é adicionado em `unban.txt` e o
   IPBan de fato desbane (`ipban status` ou observando o Windows Firewall).
7. Só depois dos passos 5 e 6 confirmados: considerar a Fase 1 validada e decidir, com André, o
   rollout pra mais máquinas e a criação da VM Azure definitiva (fora deste plano — Fase 2).

---

## Fora de escopo deste plano

- Provisionamento da VM Azure (infra real) — fica pra quando a validação do Task 6 confirmar que
  vale escalar.
- Dashboard web (visualização dos `ban_event`/`command`) — Fase 1 valida via `psql` direto; UI é
  trabalho futuro, não bloqueia a validação técnica.
- Qualquer coisa de billing ou onboarding de tenant externo — como já fixado na spec.
