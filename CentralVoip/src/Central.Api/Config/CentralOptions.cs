using System.Globalization;

namespace Central.Api.Config;

/// <summary>Toda a configuração vem de variáveis de ambiente (exigência do enunciado).</summary>
public sealed class CentralOptions
{
    public string ConnectionString { get; init; } = "";

    // SQS / MiniStack
    public string AwsRegion { get; init; } = "us-east-1";
    public string? AwsEndpointUrl { get; init; }
    public string? SqsQueueUrl { get; init; }
    public string SqsQueueName { get; init; } = "call-completed";
    // Tópico SNS (fanout): definido = a outbox publica UMA vez no tópico e cada serviço interessado
    // (Auditoria, Ramal) recebe a sua cópia na própria fila. Vazio = publica direto na fila SQS (como antes).
    public string? SnsTopicArn { get; init; }

    // Dependência instável simulada (serviço de mídia) — R5
    public int MediaLatencyMs { get; init; } = 200;
    public double MediaFailureRate { get; init; } = 0.0;
    public int MediaTimeoutMs { get; init; } = 3000;

    // Serviço de Ramal (Java). Definido = substitui a mídia simulada (autorização + compensação entre serviços)
    public string? RamalServiceUrl { get; init; }

    // Áudio pelos nós de mídia (media-1, media-2): relays RTP persistentes que publicam heartbeat no DynamoDB.
    // A Central faz Scan na tabela, escolhe o nó com mais portas livres e abre a sessão da chamada nele.
    // Desligado = o áudio vai direto entre os ramais, como antes.
    public bool AudioRelayEnabled { get; init; }
    public string AudioNodesTable { get; init; } = "media-nodes";      // tabela DynamoDB dos heartbeats
    public int AudioNodeStaleSeconds { get; init; } = 15;              // heartbeat mais velho que isso = nó morto
    public int AudioStartTimeoutMs { get; init; } = 3000;              // prazo para alocar a sessão; passou, compensa

    // Escala do serviço de Ramal pela demanda (a Central muda o desiredCount do serviço ECS do Ramal)
    public bool RamalScalerEnabled { get; init; }
    public string RamalScalerCluster { get; init; } = "";
    public string RamalScalerService { get; init; } = "ramal";
    public int RamalScalerMin { get; init; } = 1;
    public int RamalScalerMax { get; init; } = 3;
    public int RamalScalerCallsPerTask { get; init; } = 1;          // 1 = uma réplica por conversa
    public int RamalScalerScaleInSeconds { get; init; } = 60;       // demanda baixa por este tempo = desce
    public int RamalScalerIntervalMs { get; init; } = 2000;

    // Regras de chamada
    public int RingTimeoutSeconds { get; init; } = 30;
    public int ConnectingStaleSeconds { get; init; } = 15;

    // Proxy/registrar SIP real (MicroSIP). Apenas UMA instância deve habilitar (porta UDP única).
    public bool SipEnabled { get; init; }
    public int SipPort { get; init; } = 5060;
    public string SipPublicHost { get; init; } = "127.0.0.1"; // endereço que os ramais alcançam (IP do host)
    public int SipPublicPort { get; init; }                   // 0 = igual à porta local
    public int SipSetupTimeoutMs { get; init; } = 10000;

    // Workers
    public int PollIntervalMs { get; init; } = 250;
    public int OutboxBatchSize { get; init; } = 10;

    public static CentralOptions FromEnvironment()
    {
        static string? Env(string k) => Environment.GetEnvironmentVariable(k) is { Length: > 0 } v ? v : null;
        static int Int(string k, int d) => Env(k) is { } v ? int.Parse(v, CultureInfo.InvariantCulture) : d;
        static double Dbl(string k, double d) => Env(k) is { } v ? double.Parse(v, CultureInfo.InvariantCulture) : d;
        static bool Bool(string k) => Env(k) is { } v && v.Equals("true", StringComparison.OrdinalIgnoreCase);

        var d = new CentralOptions();
        return new CentralOptions
        {
            // Sem senha padrão: faltou a variável, a Central não sobe (em vez de tentar central/central)
            ConnectionString = Env("DATABASE_CONNECTION_STRING")
                ?? throw new InvalidOperationException("DATABASE_CONNECTION_STRING é obrigatória"),
            AwsRegion = Env("AWS_REGION") ?? d.AwsRegion,
            AwsEndpointUrl = Env("AWS_ENDPOINT_URL"),
            SqsQueueUrl = Env("SQS_QUEUE_URL"),
            SqsQueueName = Env("SQS_QUEUE_NAME") ?? d.SqsQueueName,
            SnsTopicArn = Env("SNS_TOPIC_ARN"),
            MediaLatencyMs = Int("MEDIA_LATENCY_MS", d.MediaLatencyMs),
            MediaFailureRate = Dbl("MEDIA_FAILURE_RATE", d.MediaFailureRate),
            MediaTimeoutMs = Int("MEDIA_TIMEOUT_MS", d.MediaTimeoutMs),
            RamalServiceUrl = Env("RAMAL_SERVICE_URL"),
            AudioRelayEnabled = Bool("AUDIO_RELAY_ENABLED"),
            AudioNodesTable = Env("AUDIO_NODES_TABLE") ?? d.AudioNodesTable,
            AudioNodeStaleSeconds = Int("AUDIO_NODE_STALE_SECONDS", d.AudioNodeStaleSeconds),
            AudioStartTimeoutMs = Int("AUDIO_START_TIMEOUT_MS", d.AudioStartTimeoutMs),
            RamalScalerEnabled = Bool("RAMAL_SCALER_ENABLED"),
            RamalScalerCluster = Env("RAMAL_SCALER_CLUSTER") ?? d.RamalScalerCluster,
            RamalScalerService = Env("RAMAL_SCALER_SERVICE") ?? d.RamalScalerService,
            RamalScalerMin = Int("RAMAL_SCALER_MIN", d.RamalScalerMin),
            RamalScalerMax = Int("RAMAL_SCALER_MAX", d.RamalScalerMax),
            RamalScalerCallsPerTask = Int("RAMAL_SCALER_CALLS_PER_TASK", d.RamalScalerCallsPerTask),
            RamalScalerScaleInSeconds = Int("RAMAL_SCALER_SCALE_IN_SECONDS", d.RamalScalerScaleInSeconds),
            RamalScalerIntervalMs = Int("RAMAL_SCALER_INTERVAL_MS", d.RamalScalerIntervalMs),
            RingTimeoutSeconds = Int("RING_TIMEOUT_SECONDS", d.RingTimeoutSeconds),
            ConnectingStaleSeconds = Int("CONNECTING_STALE_SECONDS", d.ConnectingStaleSeconds),
            SipEnabled = Env("SIP_ENABLED") is { } se && se.Equals("true", StringComparison.OrdinalIgnoreCase),
            SipPort = Int("SIP_PORT", d.SipPort),
            SipPublicHost = Env("SIP_PUBLIC_HOST") ?? d.SipPublicHost,
            SipPublicPort = Int("SIP_PUBLIC_PORT", d.SipPublicPort),
            SipSetupTimeoutMs = Int("SIP_SETUP_TIMEOUT_MS", d.SipSetupTimeoutMs),
            PollIntervalMs = Int("POLL_INTERVAL_MS", d.PollIntervalMs),
            OutboxBatchSize = Int("OUTBOX_BATCH_SIZE", d.OutboxBatchSize),
        };
    }
}
