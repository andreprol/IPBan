const crypto = require('crypto');
const { pool } = require('../db/pool');

function hashApiKey(key) {
  return crypto.createHash('sha256').update(key, 'utf8').digest('hex');
}

// Autentica um sistema do cliente (ex.: Delirio Manager) pela chave de API do
// tenant. Mensagem de erro unica pra nao revelar se a chave existe/foi revogada.
async function tenantAuth(req, res, next) {
  const header = req.headers.authorization || '';
  const key = header.startsWith('Bearer ') ? header.slice(7).trim() : '';
  if (!key) {
    return res.status(401).json({ error: 'unauthorized' });
  }

  try {
    const { rows } = await pool.query(
      `SELECT tenant_id FROM tenant_api_key
       WHERE key_hash = $1 AND revoked_at IS NULL`,
      [hashApiKey(key)]
    );
    if (rows.length === 0) {
      return res.status(401).json({ error: 'unauthorized' });
    }
    req.tenantId = rows[0].tenant_id;
    next();
  } catch (err) {
    next(err);
  }
}

module.exports = { tenantAuth, hashApiKey };
