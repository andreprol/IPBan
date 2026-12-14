const crypto = require('crypto');
const net = require('net');

const MAX_IPS = 10000;

// Faixas que nunca podem ir pra lista negra: rede interna da loja, loopback,
// link-local, CGNAT, multicast, documentacao/benchmark, reservadas. Bloquear
// uma delas pode cortar o acesso da propria loja ou do acesso remoto.
// Listas separadas: o BlockList do Node casa IPv4 com regra IPv6 mapeada
// (::ffff:0:0/96), o que recusaria todo IPv4 publico.
const RESERVED_V4 = new net.BlockList();
const RESERVED_V6 = new net.BlockList();
[
  ['0.0.0.0', 8], ['10.0.0.0', 8], ['100.64.0.0', 10], ['127.0.0.0', 8],
  ['169.254.0.0', 16], ['172.16.0.0', 12], ['192.0.0.0', 24], ['192.0.2.0', 24],
  ['192.168.0.0', 16], ['198.18.0.0', 15], ['198.51.100.0', 24], ['203.0.113.0', 24],
  ['224.0.0.0', 4], ['240.0.0.0', 4],
].forEach(([addr, prefix]) => RESERVED_V4.addSubnet(addr, prefix, 'ipv4'));
[
  ['::', 128], ['::1', 128], ['::ffff:0:0', 96], ['64:ff9b::', 96], ['100::', 64],
  ['2001:db8::', 32], ['fc00::', 7], ['fe80::', 10], ['ff00::', 8],
].forEach(([addr, prefix]) => RESERVED_V6.addSubnet(addr, prefix, 'ipv6'));

// Devolve o IP normalizado, ou null se nao for um IP publico unico (CIDR,
// hostname, faixa reservada etc. sao recusados).
function normalizePublicIp(value) {
  if (typeof value !== 'string') return null;
  const ip = value.trim();
  const family = net.isIP(ip);
  if (family === 0) return null;
  const reserved = family === 4 ? RESERVED_V4.check(ip, 'ipv4') : RESERVED_V6.check(ip, 'ipv6');
  if (reserved) return null;
  // IPv6: forma canonica (minusculas) pra lista/versao nao depender de grafia.
  return family === 4 ? ip : new net.SocketAddress({ address: ip, family: 'ipv6' }).address;
}

// Valida a lista inteira. Retorna { ips, invalid }: ips ordenados e sem
// repeticao; invalid com os valores recusados (no maximo 20, pra resposta curta).
function validateBlocklist(input) {
  if (!Array.isArray(input)) return { error: 'ips deve ser uma lista' };
  if (input.length > MAX_IPS) return { error: `no maximo ${MAX_IPS} IPs por loja` };

  const ok = new Set();
  const invalid = [];
  for (const raw of input) {
    const ip = normalizePublicIp(raw);
    if (ip) ok.add(ip);
    else invalid.push(typeof raw === 'string' ? raw : String(raw));
  }
  return { ips: [...ok].sort(), invalid: invalid.slice(0, 20), invalidCount: invalid.length };
}

function blocklistVersion(sortedIps) {
  return crypto.createHash('sha256').update(sortedIps.join('\n'), 'utf8').digest('hex');
}

module.exports = { normalizePublicIp, validateBlocklist, blocklistVersion, MAX_IPS };
