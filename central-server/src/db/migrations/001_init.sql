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
