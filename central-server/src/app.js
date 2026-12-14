const path = require('path');
const express = require('express');
const heartbeatRouter = require('./routes/heartbeat');
const blocklistRouter = require('./routes/blocklist');
const machinesRouter = require('./routes/machines');

const app = express();
// /api/sites antes do express.json global: a rota tem limite de corpo proprio (1MB)
// pra lista negra; o parser global (100KB) recusaria listas grandes antes dela.
app.use('/api/sites', blocklistRouter);
app.use('/api/sites', machinesRouter);
app.use(express.json());
app.use('/api/heartbeat', heartbeatRouter);

// FEATURE_SERVE_DIST: expõe os binários publicados (publish/) estático pelo
// mesmo túnel do heartbeat, só pra baixar o bundle de deploy durante a
// validação manual do Step 7 (maquina real). Desligado por padrão -- nunca
// deixar ligado em produção sem necessidade real.
if (process.env.FEATURE_SERVE_DIST === 'true') {
  app.use('/dist', express.static(path.join(__dirname, '../../publish')));
}

// eslint-disable-next-line no-unused-vars
app.use((err, req, res, next) => {
  // Erros do body-parser (JSON invalido, corpo grande demais) sao do cliente.
  if (err.type === 'entity.too.large') {
    return res.status(413).json({ error: 'corpo grande demais' });
  }
  if (err.type === 'entity.parse.failed') {
    return res.status(400).json({ error: 'JSON invalido' });
  }
  console.error(err);
  res.status(500).json({ error: 'internal error' });
});

if (require.main === module) {
  const port = process.env.PORT || 3000;
  app.listen(port, () => console.log(`central-server ouvindo na porta ${port}`));
}

module.exports = app;
