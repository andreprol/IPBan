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
