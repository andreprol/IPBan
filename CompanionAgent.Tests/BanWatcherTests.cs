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

        SqliteConnection.ClearAllPools();
        File.Delete(dbPath);
    }

    [Fact]
    public void GetBansSince_IgnoraBansAnterioresAoCursor()
    {
        var dbPath = CreateFakeIpBanDb();
        var watcher = new BanWatcher(dbPath);

        var bans = watcher.GetBansSince(1733400000);

        Assert.Empty(bans);

        SqliteConnection.ClearAllPools();
        File.Delete(dbPath);
    }
}
