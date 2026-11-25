using System.Globalization;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace AudioRelay;

/// <summary>Configuração do nó de mídia, toda por variável de ambiente (o Terraform preenche).</summary>
public sealed record NodeOptions
{
    /// <summary>Cada sessão (chamada) usa 4 portas UDP: RTP e RTCP da perna A, RTP e RTCP da perna B.</summary>
    public const int PortsPerSession = 4;

    /// <summary>Nome do nó (chave na tabela media-nodes): media-1, media-2...</summary>
    public string NodeId { get; init; } = "media-1";

    public IPAddress Bind { get; init; } = IPAddress.Any;

    /// <summary>Faixa UDP do nó. media-1: 10000-10039, media-2: 10100-10139 (10 chamadas cada).</summary>
    public int PortMin { get; init; } = 10000;
    public int PortMax { get; init; } = 10039;

    /// <summary>
    /// Porta TCP da API de controle (/sessions, /health, /stats). Padrão: o mesmo número de PortMin
    /// (TCP e UDP não disputam porta), para dois nós no mesmo host não colidirem.
    /// </summary>
    public int ControlPort { get; init; } = 10000;

    /// <summary>Endereço que os ramais (RTP) e a Central (controle) alcançam. null = IP da interface do container.</summary>
    public string? AdvertiseHost { get; init; }

    /// <summary>Tabela DynamoDB onde o nó publica o heartbeat.</summary>
    public string NodesTable { get; init; } = "media-nodes";

    /// <summary>Intervalo do heartbeat. Zero desliga (nó isolado, sem DynamoDB).</summary>
    public TimeSpan HeartbeatInterval { get; init; } = TimeSpan.FromSeconds(5);

    /// <summary>expires_at = agora + isto (TTL do DynamoDB apaga nós mortos).</summary>
    public TimeSpan HeartbeatTtl { get; init; } = TimeSpan.FromSeconds(30);

    /// <summary>Sessão sem nenhum pacote por este tempo é liberada sozinha (Central caiu, DELETE perdido).</summary>
    public TimeSpan IdleTimeout { get; init; } = TimeSpan.FromSeconds(90);

    /// <summary>Se o endereço travado de uma perna ficar calado por este tempo, outro endereço pode assumir.</summary>
    public TimeSpan Relatch { get; init; } = TimeSpan.FromSeconds(5);

    public string AwsRegion { get; init; } = "us-east-1";

    /// <summary>MiniStack: o ECS dele injeta AWS_ENDPOINT_URL. Na AWS fica vazio e vale o endpoint padrão.</summary>
    public string? AwsEndpointUrl { get; init; }

    public int Slots => (PortMax - PortMin + 1) / PortsPerSession;
    public int TotalPorts => Slots * PortsPerSession;

    public static NodeOptions FromEnvironment()
    {
        static string? Env(string k) => Environment.GetEnvironmentVariable(k) is { Length: > 0 } v ? v : null;
        static int Int(string k, int d) => Env(k) is { } v ? int.Parse(v, CultureInfo.InvariantCulture) : d;

        var d = new NodeOptions();
        var portMin = Int("PORT_MIN", d.PortMin);
        var o = new NodeOptions
        {
            NodeId = Env("NODE_ID") ?? d.NodeId,
            Bind = Env("BIND_ADDRESS") is { } b ? IPAddress.Parse(b) : d.Bind,
            PortMin = portMin,
            PortMax = Int("PORT_MAX", portMin + 39),
            ControlPort = Int("CONTROL_PORT", portMin),
            AdvertiseHost = Env("ADVERTISE_HOST"),
            NodesTable = Env("MEDIA_NODES_TABLE") ?? d.NodesTable,
            HeartbeatInterval = TimeSpan.FromSeconds(Int("HEARTBEAT_SECONDS", (int)d.HeartbeatInterval.TotalSeconds)),
            HeartbeatTtl = TimeSpan.FromSeconds(Int("HEARTBEAT_TTL_SECONDS", (int)d.HeartbeatTtl.TotalSeconds)),
            IdleTimeout = TimeSpan.FromSeconds(Int("IDLE_TIMEOUT_SECONDS", (int)d.IdleTimeout.TotalSeconds)),
            Relatch = TimeSpan.FromMilliseconds(Int("RELATCH_MS", (int)d.Relatch.TotalMilliseconds)),
            AwsRegion = Env("AWS_REGION") ?? Env("AWS_DEFAULT_REGION") ?? d.AwsRegion,
            AwsEndpointUrl = Env("AWS_ENDPOINT_URL"),
        };
        o.Validate();
        return o;
    }

    public void Validate()
    {
        if (PortMin < 1024 || PortMax > 65535 || PortMax < PortMin)
            throw new ArgumentException($"Faixa de portas inválida: {PortMin}-{PortMax}");
        if (Slots < 1)
            throw new ArgumentException($"A faixa {PortMin}-{PortMax} precisa de pelo menos {PortsPerSession} portas");
    }

    /// <summary>IPv4 da primeira interface ativa que não é loopback nem link-local (a ENI da task no awsvpc).</summary>
    public static string DetectHost()
    {
        var ip = NetworkInterface.GetAllNetworkInterfaces()
            .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType != NetworkInterfaceType.Loopback)
            .SelectMany(n => n.GetIPProperties().UnicastAddresses)
            .Select(a => a.Address)
            .FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork && !IPAddress.IsLoopback(a) &&
                                 !a.ToString().StartsWith("169.254.", StringComparison.Ordinal));
        return ip?.ToString() ?? "127.0.0.1";
    }
}
