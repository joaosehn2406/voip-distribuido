using System.Globalization;
using Amazon.DynamoDBv2;
using Amazon.DynamoDBv2.Model;
using Central.Api.Config;

namespace Central.Api.Media;

public sealed record MediaNode(string NodeId, string Host, string ControlUrl, int FreePorts, int TotalPorts, long LastHeartbeat);

public interface IMediaNodeDirectory
{
    Task<IReadOnlyList<MediaNode>> ScanAsync(CancellationToken ct);
}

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
    public const int PortsPerCall = 4;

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
