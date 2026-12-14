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

// Lista negra da loja. So vem quando a versao da loja difere da que o
// Companion informou ter aplicado (ausente = nada a fazer).
public record BlocklistDto(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("ips")] List<string> Ips);

public record HeartbeatResponse(
    [property: JsonPropertyName("commands")] List<CommandDto> Commands,
    [property: JsonPropertyName("blocklist")] BlocklistDto? Blocklist = null);

public record BanEventDto(
    [property: JsonPropertyName("ip_address")] string IpAddress,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("banned_at")] DateTimeOffset BannedAt);

public class HeartbeatClient(HttpClient httpClient, string apiToken)
{
    // blocklistVersion: versao da lista negra ja aplicada (null = nenhuma). O
    // campo vai sempre, mesmo null: e assim que o central sabe que este
    // Companion entende lista negra.
    public async Task<HeartbeatResponse> SendAsync(IEnumerable<BanEventDto> events, string? blocklistVersion = null)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, "/api/heartbeat");
        request.Headers.Authorization = new("Bearer", apiToken);
        request.Content = JsonContent.Create(new HeartbeatRequest(events, blocklistVersion));

        using var response = await httpClient.SendAsync(request);
        response.EnsureSuccessStatusCode();

        var result = await response.Content.ReadFromJsonAsync<HeartbeatResponse>();
        return result ?? new HeartbeatResponse([]);
    }
}

public record HeartbeatRequest(
    [property: JsonPropertyName("events")] IEnumerable<BanEventDto> Events,
    [property: JsonPropertyName("blocklist_version")] string? BlocklistVersion);
