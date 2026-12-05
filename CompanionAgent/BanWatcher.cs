using Microsoft.Data.Sqlite;

namespace CompanionAgent;

public record BanRecord(string IpAddress, long BanDateUnix);

public class BanWatcher(string dbPath)
{
    public List<BanRecord> GetBansSince(long cursorUnix)
    {
        var result = new List<BanRecord>();

        using var connection = new SqliteConnection($"Data Source={dbPath};Mode=ReadOnly");
        connection.Open();

        var command = connection.CreateCommand();
        command.CommandText = @"
            SELECT IPAddressText, BanDate FROM IPAddresses
            WHERE BanDate IS NOT NULL AND BanDate > $cursor
            ORDER BY BanDate ASC";
        command.Parameters.AddWithValue("$cursor", cursorUnix);

        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            result.Add(new BanRecord(reader.GetString(0), reader.GetInt64(1)));
        }

        return result;
    }
}
