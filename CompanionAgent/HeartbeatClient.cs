using System.Net.Http.Json;
using System.Text.Json.Serialization;

namespace CompanionAgent;

// JSON property names in snake_case to exactly match what the central-server
// (Node/Express) sends and expects — without this, PascalCase (C# default)
// doesn't match "ip_address"/"type" and deserialization silently fails
// (Commands would always come back empty).
public record CommandDto(
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("ip_address")] string IpAddress);

public record HeartbeatResponse(
    [property: JsonPropertyName("commands")] List<CommandDto> Commands);

public record BanEventDto(
    [property: JsonPropertyName("ip_address")] string IpAddress,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("banned_at")] DateTimeOffset BannedAt);

public class HeartbeatClient(HttpClient httpClient, string apiToken)
{
    public async Task<HeartbeatResponse> SendAsync(IEnumerable<BanEventDto> events)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, "/api/heartbeat");
        request.Headers.Authorization = new("Bearer", apiToken);
        request.Content = JsonContent.Create(new { events });

        using var response = await httpClient.SendAsync(request);
        response.EnsureSuccessStatusCode();

        var result = await response.Content.ReadFromJsonAsync<HeartbeatResponse>();
        return result ?? new HeartbeatResponse([]);
    }
}
