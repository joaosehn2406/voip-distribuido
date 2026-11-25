using System.Globalization;
using Amazon.DynamoDBv2;
using Amazon.DynamoDBv2.Model;

namespace AudioRelay;

/// <summary>
/// Publica o nó na tabela media-nodes (DynamoDB) a cada HeartbeatInterval, e também logo depois de cada
/// alocação/liberação, para a Central enxergar as portas livres sem esperar o próximo ciclo.
/// A Central faz Scan, descarta nós com last_heartbeat velho e escolhe o que tem mais portas livres.
/// Ao encerrar, o nó apaga o próprio item; se morrer sem apagar, o item envelhece (e o TTL o remove).
/// </summary>
public sealed class Heartbeat(IAmazonDynamoDB ddb, NodeOptions o, string host, string controlUrl,
    SessionManager sessions, Action<string> log)
{
    private readonly SemaphoreSlim _wake = new(0, 1);
    private readonly long _startedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
    private bool _healthy = true;

    /// <summary>Pede um heartbeat fora do ciclo (não acumula: vários pedidos seguidos viram um).</summary>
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
            // O áudio das sessões abertas continua; só a Central deixa de ver este nó (até voltar).
            if (_healthy) log($"heartbeat falhou ({ex.GetType().Name}: {ex.Message}); tentando de novo a cada ciclo");
            _healthy = false;
        }
    }

    /// <summary>Encerramento limpo: some da tabela na hora, sem esperar o heartbeat envelhecer.</summary>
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
            cfg.ServiceURL = url;                 // MiniStack (o ECS dele injeta AWS_ENDPOINT_URL)
            cfg.AuthenticationRegion = o.AwsRegion;
        }
        else cfg.RegionEndpoint = Amazon.RegionEndpoint.GetBySystemName(o.AwsRegion);
        cfg.Timeout = TimeSpan.FromSeconds(3);
        cfg.MaxErrorRetry = 1;
        return new AmazonDynamoDBClient(cfg);    // AWS real: credenciais da task role
    }
}
