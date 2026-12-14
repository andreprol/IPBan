using System.Net;
using System.Net.Sockets;

namespace CompanionAgent;

// Mesma regra do central (central-server/src/blocklist/ipValidation.js): so IP
// publico unico. Defesa em profundidade -- um central com bug ou comprometido
// nao pode mandar 0.0.0.0/0, CIDR, rede interna ou nome de usuario pra
// Blacklist permanente e cortar o acesso (RDP, acesso remoto) da maquina.
public static class PublicIpValidator
{
    private static readonly (IPAddress Network, int Prefix)[] Reserved =
    [
        .. new[]
        {
            ("0.0.0.0", 8), ("10.0.0.0", 8), ("100.64.0.0", 10), ("127.0.0.0", 8),
            ("169.254.0.0", 16), ("172.16.0.0", 12), ("192.0.0.0", 24), ("192.0.2.0", 24),
            ("192.168.0.0", 16), ("198.18.0.0", 15), ("198.51.100.0", 24), ("203.0.113.0", 24),
            ("224.0.0.0", 4), ("240.0.0.0", 4),
            ("::", 128), ("::1", 128), ("::ffff:0:0", 96), ("64:ff9b::", 96), ("100::", 64),
            ("2001:db8::", 32), ("fc00::", 7), ("fe80::", 10), ("ff00::", 8),
        }.Select(r => (IPAddress.Parse(r.Item1), r.Item2)),
    ];

    public static bool IsPublicSingleIp(string? value)
    {
        if (string.IsNullOrEmpty(value) || value.Length > 45)
        {
            return false;
        }
        // IPAddress.TryParse aceita formas soltas ("1" vira 0.0.0.1, "1.2.3"
        // etc.). Exige a forma canonica: o texto tem que ser igual ao que o
        // parse devolve -- isso tambem recusa espaco, '/', ',', ';', '%'.
        if (!IPAddress.TryParse(value, out var ip) ||
            !string.Equals(ip.ToString(), value, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }
        if (ip.AddressFamily is not (AddressFamily.InterNetwork or AddressFamily.InterNetworkV6))
        {
            return false;
        }
        return !Reserved.Any(r => r.Network.AddressFamily == ip.AddressFamily && InPrefix(ip, r.Network, r.Prefix));
    }

    private static bool InPrefix(IPAddress ip, IPAddress network, int prefix)
    {
        var a = ip.GetAddressBytes();
        var b = network.GetAddressBytes();
        var fullBytes = prefix / 8;
        for (var i = 0; i < fullBytes; i++)
        {
            if (a[i] != b[i])
            {
                return false;
            }
        }
        var remainingBits = prefix % 8;
        if (remainingBits == 0)
        {
            return true;
        }
        var mask = (byte)(0xFF << (8 - remainingBits));
        return (a[fullBytes] & mask) == (b[fullBytes] & mask);
    }
}
