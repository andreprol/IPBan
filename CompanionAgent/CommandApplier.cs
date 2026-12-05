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
