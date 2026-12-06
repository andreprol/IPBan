const { Pool } = require('pg');

// Testes rodam com NODE_ENV=test (Jest seta isso sozinho) e fazem DELETE de
// tenant/site/machine/etc no afterAll -- rodar isso contra o banco de
// desenvolvimento/produção apaga dado real sem aviso (aconteceu de verdade em
// 05/12/2026, zerou o seed da frota + a máquina de teste do Bruno). Em test,
// exige TEST_DATABASE_URL explícito: nunca cai de volta pro DATABASE_URL.
const connectionString =
  process.env.NODE_ENV === 'test' ? process.env.TEST_DATABASE_URL : process.env.DATABASE_URL;

if (process.env.NODE_ENV === 'test' && !connectionString) {
  throw new Error(
    'TEST_DATABASE_URL não configurado -- testes não podem rodar contra DATABASE_URL (apagam dados reais no afterAll)'
  );
}

const pool = new Pool({
  connectionString,
  ssl: process.env.DATABASE_SSL === 'true' ? { rejectUnauthorized: false } : false,
});

module.exports = { pool };
