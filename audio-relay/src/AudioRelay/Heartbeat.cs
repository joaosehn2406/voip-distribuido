using System.Globalization;
using Amazon.DynamoDBv2;
using Amazon.DynamoDBv2.Model;

namespace AudioRelay;

public sealed class Heartbeat(IAmazonDynamoDB ddb, NodeOptions o, string host, string controlUrl,
    SessionManager sessions, Action<string> log)
{
    private readonly SemaphoreSlim _wake = new(0, 1);
    private readonly long _startedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
    private bool _healthy = true;

    public void Poke()
    {
        try { _wake.Release(); } catch (SemaphoreFullException) { }
    }

    public async Task RunAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            await BeatAsync(ct);
            try { await _wake.WaitAsync(o.HeartbeatInterval, ct); }
            catch (OperationCanceledException) { return; }
        }
    }

    public async Task BeatAsync(CancellationToken ct)
    {
        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        try
        {
            await ddb.PutItemAsync(new PutItemRequest
            {
                TableName = o.NodesTable,
                Item = new Dictionary<string, AttributeValue>
                {
                    ["node_id"] = new() { S = o.NodeId },
                    ["host"] = new() { S = host },
                    ["control_url"] = new() { S = controlUrl },
                    ["port_min"] = N(o.PortMin),
                    ["port_max"] = N(o.PortMax),
                    ["total_ports"] = N(o.TotalPorts),
                    ["free_ports"] = N(sessions.FreePorts),
                    ["active_sessions"] = N(sessions.ActiveSessions),
                    ["last_heartbeat"] = N(now),
                    ["started_at"] = N(_startedAt),
                    ["expires_at"] = N(now + (long)o.HeartbeatTtl.TotalSeconds),
                },
            }, ct);
            if (!_healthy) log($"heartbeat restabelecido em {o.NodesTable}");
            _healthy = true;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception ex)
        {
            if (_healthy) log($"heartbeat falhou ({ex.GetType().Name}: {ex.Message}); tentando de novo a cada ciclo");
            _healthy = false;
        }
    }

    public async Task RemoveAsync()
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(3));
        try
        {
            await ddb.DeleteItemAsync(new DeleteItemRequest
            {
                TableName = o.NodesTable,
                Key = new Dictionary<string, AttributeValue> { ["node_id"] = new() { S = o.NodeId } },
            }, timeout.Token);
            log($"removido de {o.NodesTable}");
        }
        catch (Exception ex) { log($"não consegui me remover de {o.NodesTable}: {ex.Message}"); }
    }

    private static AttributeValue N(long v) => new() { N = v.ToString(CultureInfo.InvariantCulture) };

    public static IAmazonDynamoDB CreateClient(NodeOptions o)
    {
        var cfg = new AmazonDynamoDBConfig();
        if (o.AwsEndpointUrl is { } url)
        {
            cfg.ServiceURL = url;
            cfg.AuthenticationRegion = o.AwsRegion;
        }
        else cfg.RegionEndpoint = Amazon.RegionEndpoint.GetBySystemName(o.AwsRegion);
        cfg.Timeout = TimeSpan.FromSeconds(3);
        cfg.MaxErrorRetry = 1;
        return new AmazonDynamoDBClient(cfg);
    }
}
