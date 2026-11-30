using System.Globalization;
using Amazon.DynamoDBv2;
using Amazon.DynamoDBv2.Model;
using Central.Api.Config;

namespace Central.Api.Media;

/// <summary>Um nó de mídia (media-1, media-2...) como aparece no último heartbeat dele na tabela media-nodes.</summary>
/// <param name="Host">Endereço que os ramais alcançam (vai no SDP).</param>
/// <param name="ControlUrl">API de controle do nó (PUT/DELETE /sessions/{callId}).</param>
/// <param name="LastHeartbeat">Segundos Unix do último heartbeat (o nó publica a cada 5 s).</param>
public sealed record MediaNode(string NodeId, string Host, string ControlUrl, int FreePorts, int TotalPorts, long LastHeartbeat);

/// <summary>Onde a Central descobre os nós de mídia vivos.</summary>
public interface IMediaNodeDirectory
{
    Task<IReadOnlyList<MediaNode>> ScanAsync(CancellationToken ct);
}

/// <summary>Scan na tabela media-nodes (DynamoDB). Poucos itens (um por nó): o Scan inteiro é barato.</summary>
public sealed class DynamoMediaNodeDirectory(IAmazonDynamoDB ddb, CentralOptions opt) : IMediaNodeDirectory
{
    public async Task<IReadOnlyList<MediaNode>> ScanAsync(CancellationToken ct)
    {
        var nodes = new List<MediaNode>();
        Dictionary<string, AttributeValue>? startKey = null;
        do
        {
            var page = await ddb.ScanAsync(new ScanRequest
            {
                TableName = opt.AudioNodesTable,
                ConsistentRead = true,
                ExclusiveStartKey = startKey,
            }, ct);
            foreach (var item in page.Items ?? [])
                if (TryParse(item) is { } node) nodes.Add(node);
            startKey = page.LastEvaluatedKey is { Count: > 0 } k ? k : null;
        } while (startKey is not null);
        return nodes;
    }

    /// <summary>Item incompleto (ex.: escrito à mão) é ignorado em vez de derrubar a chamada.</summary>
    public static MediaNode? TryParse(Dictionary<string, AttributeValue> item)
    {
        string? S(string k) => item.TryGetValue(k, out var v) && !string.IsNullOrEmpty(v.S) ? v.S : null;
        long? N(string k) => item.TryGetValue(k, out var v) && long.TryParse(v.N, NumberStyles.Integer, CultureInfo.InvariantCulture, out var n) ? n : null;

        if (S("node_id") is not { } id || S("host") is not { } host || S("control_url") is not { } url ||
            N("free_ports") is not { } free || N("last_heartbeat") is not { } beat)
            return null;
        return new MediaNode(id, host, url, (int)free, (int)(N("total_ports") ?? free), beat);
    }
}

public static class MediaNodeSelector
{
    /// <summary>Uma chamada ocupa 4 portas no nó (RTP + RTCP de cada perna).</summary>
    public const int PortsPerCall = 4;

    /// <summary>
    /// Candidatos em ordem de preferência: só nós com heartbeat recente e espaço para uma chamada, do que tem
    /// MAIS portas livres para o que tem menos (empate: nome do nó, para a escolha ser determinística).
    /// Heartbeat "do futuro" além da mesma tolerância também é descartado: relógio errado no nó não pode
    /// deixá-lo eternamente vivo.
    /// </summary>
    public static IReadOnlyList<MediaNode> Rank(IEnumerable<MediaNode> nodes, DateTimeOffset now, TimeSpan stale)
    {
        var oldest = now.ToUnixTimeSeconds() - (long)stale.TotalSeconds;
        var newest = now.ToUnixTimeSeconds() + (long)stale.TotalSeconds;
        return nodes
            .Where(n => n.LastHeartbeat >= oldest && n.LastHeartbeat <= newest && n.FreePorts >= PortsPerCall)
            .OrderByDescending(n => n.FreePorts)
            .ThenBy(n => n.NodeId, StringComparer.Ordinal)
            .ToList();
    }
}
