using System.Globalization;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace AudioRelay;

public sealed record NodeOptions
{
    public const int PortsPerSession = 4;

    public string NodeId { get; init; } = "media-1";

    public IPAddress Bind { get; init; } = IPAddress.Any;

    public int PortMin { get; init; } = 10000;
    public int PortMax { get; init; } = 10039;

    public int ControlPort { get; init; } = 10000;

    public string? AdvertiseHost { get; init; }

    public string NodesTable { get; init; } = "media-nodes";

    public TimeSpan HeartbeatInterval { get; init; } = TimeSpan.FromSeconds(5);

    public TimeSpan HeartbeatTtl { get; init; } = TimeSpan.FromSeconds(30);

    public TimeSpan IdleTimeout { get; init; } = TimeSpan.FromSeconds(90);

    public TimeSpan Relatch { get; init; } = TimeSpan.FromSeconds(5);

    public string AwsRegion { get; init; } = "us-east-1";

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
