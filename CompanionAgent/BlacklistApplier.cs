using System.Xml;

namespace CompanionAgent;

// Aplica a lista negra da loja (vinda do central) na chave Blacklist do
// ipban.override.config. O IPBan relê esse arquivo sozinho e bloqueia os IPs na
// regra de firewall GlobalBlacklist, que nunca expira (diferente de ban.txt,
// que vira ban temporario de BanTime).
//
// A Blacklist desta maquina passa a ser do central: o valor e substituido
// inteiro a cada lista nova. As outras chaves do override ficam intactas.
public class BlacklistApplier(string ipBanDirectory)
{
    public const string OverrideFileName = "ipban.override.config";
    private const string BlacklistKey = "Blacklist";

    // Versao aplicada so em memoria: apos reiniciar o servico o Companion manda
    // null, recebe a lista de novo e confere o arquivo -- se alguem mexeu no
    // override (ou o IPBan foi reinstalado), a lista volta sozinha.
    public string? AppliedVersion { get; private set; }

    private string OverridePath => Path.Combine(ipBanDirectory, OverrideFileName);

    // Retorna true se o arquivo foi reescrito, false se ja estava igual.
    // Lista com qualquer item que nao seja IP publico unico e recusada INTEIRA
    // (InvalidDataException): nada e gravado e a versao nao avanca.
    public bool Apply(string version, IReadOnlyCollection<string> ips)
    {
        var invalid = ips.Where(ip => !PublicIpValidator.IsPublicSingleIp(ip)).Take(5).ToList();
        if (invalid.Count > 0)
        {
            throw new InvalidDataException(
                $"lista negra recusada: itens que nao sao IP publico unico (ex.: {string.Join(", ", invalid)})");
        }

        var doc = LoadOrCreate();
        var appSettings = doc.SelectSingleNode("/configuration/appSettings")
            ?? doc.DocumentElement!.AppendChild(doc.CreateElement("appSettings"))!;

        var newValue = string.Join(",", ips);
        var node = appSettings.SelectSingleNode($"add[@key='{BlacklistKey}']") as XmlElement;
        if (node is not null && node.GetAttribute("value") == newValue)
        {
            AppliedVersion = version;
            return false;
        }

        if (node is null)
        {
            node = doc.CreateElement("add");
            node.SetAttribute("key", BlacklistKey);
            appSettings.AppendChild(node);
        }
        node.SetAttribute("value", newValue);

        WriteAtomically(doc);
        AppliedVersion = version;
        return true;
    }

    private XmlDocument LoadOrCreate()
    {
        var doc = new XmlDocument { PreserveWhitespace = true };
        if (File.Exists(OverridePath))
        {
            // Arquivo ilegivel (ex.: lido no meio de um salvamento manual, ou
            // corrompido) NUNCA e sobrescrito: isso apagaria Whitelist e as outras
            // chaves do admin. XmlException sobe, o Worker loga e tenta de novo
            // no proximo heartbeat.
            doc.Load(OverridePath);
            if (doc.DocumentElement?.Name != "configuration")
            {
                throw new InvalidDataException($"{OverrideFileName} sem elemento <configuration> -- nao alterado");
            }
            return doc;
        }

        doc.LoadXml("<?xml version=\"1.0\"?>\n<configuration>\n  <appSettings>\n  </appSettings>\n</configuration>\n");
        return doc;
    }

    // Grava num temporario na mesma pasta e troca de uma vez: o IPBan nunca le
    // um arquivo pela metade.
    private void WriteAtomically(XmlDocument doc)
    {
        var tmp = $"{OverridePath}.{Guid.NewGuid():N}.tmp";
        try
        {
            doc.Save(tmp);
            File.Move(tmp, OverridePath, overwrite: true);
        }
        finally
        {
            if (File.Exists(tmp))
            {
                File.Delete(tmp);
            }
        }
    }
}
