using Amazon.DynamoDBv2;
using Amazon.ECS;
using Amazon.SimpleNotificationService;
using Amazon.SQS;
using Central.Api.Config;
using Central.Api.Data;
using Central.Api.Domain;
using Central.Api.Media;
using Central.Api.Workers;
using Dapper;
using Npgsql;

Dapper.DefaultTypeMap.MatchNamesWithUnderscores = true;

var builder = WebApplication.CreateBuilder(args);

var options = CentralOptions.FromEnvironment();
builder.Services.AddSingleton(options);
builder.Services.AddSingleton(NpgsqlDataSource.Create(options.ConnectionString));
builder.Services.AddSingleton<IAmazonSQS>(_ =>
{
    // Falha rápido com o broker fora (R6/F6): a outbox guarda o evento e o OutboxPublisher tenta de novo com backoff
    var cfg = new AmazonSQSConfig { Timeout = TimeSpan.FromSeconds(10), MaxErrorRetry = 1 };
    if (options.AwsEndpointUrl is { } url)
    {
        cfg.ServiceURL = url;                    // MiniStack: http://ministack:4566
        cfg.AuthenticationRegion = options.AwsRegion;
    }
    else cfg.RegionEndpoint = Amazon.RegionEndpoint.GetBySystemName(options.AwsRegion);
    return new AmazonSQSClient(cfg);             // credenciais via AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY
});
builder.Services.AddSingleton<IAmazonSimpleNotificationService>(_ =>
{
    // Fanout do call.completed (SNS_TOPIC_ARN): mesmos prazos curtos da fila; a outbox segura o evento se cair
    var cfg = new AmazonSimpleNotificationServiceConfig { Timeout = TimeSpan.FromSeconds(10), MaxErrorRetry = 1 };
    if (options.AwsEndpointUrl is { } url)
    {
        cfg.ServiceURL = url;
        cfg.AuthenticationRegion = options.AwsRegion;
    }
    else cfg.RegionEndpoint = Amazon.RegionEndpoint.GetBySystemName(options.AwsRegion);
    return new AmazonSimpleNotificationServiceClient(cfg);
});
if (options.RamalServiceUrl is { } ramalUrl)
{
    // Serviço de Ramal (Java): autoriza/reserva a chamada e é compensado se ela falhar
    builder.Services.AddHttpClient(RamalHttpClient.HttpClientName, c =>
    {
        c.BaseAddress = new Uri(ramalUrl.TrimEnd('/') + "/");
        c.Timeout = TimeSpan.FromSeconds(30);
    });
    builder.Services.AddSingleton<IMediaClient, RamalHttpClient>();
}
else builder.Services.AddSingleton<IMediaClient, SimulatedMediaClient>();
if (options.AudioRelayEnabled)
{
    // Nós de mídia (media-1, media-2): Scan na tabela media-nodes + sessão por chamada no nó escolhido
    builder.Services.AddSingleton<IAmazonDynamoDB>(_ =>
    {
        var cfg = new AmazonDynamoDBConfig { Timeout = TimeSpan.FromSeconds(5), MaxErrorRetry = 1 };
        if (options.AwsEndpointUrl is { } url)
        {
            cfg.ServiceURL = url;                // MiniStack
            cfg.AuthenticationRegion = options.AwsRegion;
        }
        else cfg.RegionEndpoint = Amazon.RegionEndpoint.GetBySystemName(options.AwsRegion);
        return new AmazonDynamoDBClient(cfg);    // AWS real: credenciais da task role
    });
    builder.Services.AddHttpClient(MediaNodeAudioRelay.HttpClientName, c => c.Timeout = TimeSpan.FromSeconds(5));
    builder.Services.AddSingleton<IMediaNodeDirectory, DynamoMediaNodeDirectory>();
    builder.Services.AddSingleton<IAudioRelay, MediaNodeAudioRelay>();
}
else builder.Services.AddSingleton<IAudioRelay, DisabledAudioRelay>();
builder.Services.AddSingleton<CallService>();
if (options.SipEnabled)
{
    builder.Services.AddSingleton<Central.Api.Sip.ISipCalls, Central.Api.Sip.SipCallsAdapter>();
    builder.Services.AddHostedService<Central.Api.Sip.SipHostedService>();
}
builder.Services.AddSingleton<IAmazonECS>(_ =>
{
    // Escala do Ramal pela demanda (RAMAL_SCALER_ENABLED): DescribeServices/UpdateService no serviço do Ramal
    var cfg = new AmazonECSConfig { Timeout = TimeSpan.FromSeconds(10), MaxErrorRetry = 1 };
    if (options.AwsEndpointUrl is { } url)
    {
        cfg.ServiceURL = url;
        cfg.AuthenticationRegion = options.AwsRegion;
    }
    else cfg.RegionEndpoint = Amazon.RegionEndpoint.GetBySystemName(options.AwsRegion);
    return new AmazonECSClient(cfg);
});
builder.Services.AddHostedService<CallWorker>();
builder.Services.AddHostedService<OutboxPublisher>();
builder.Services.AddHostedService<RamalScaler>();

var app = builder.Build();

// Postgres pode demorar a ficar pronto no compose: tenta por até ~60s.
var ds = app.Services.GetRequiredService<NpgsqlDataSource>();
for (var attempt = 1; ; attempt++)
{
    try { await Schema.EnsureAsync(ds, CancellationToken.None); break; }
    catch (Exception ex) when (attempt < 30)
    {
        app.Logger.LogWarning("Banco indisponível ({Error}); tentativa {Attempt}/30", ex.Message, attempt);
        await Task.Delay(2000);
    }
}

app.MapGet("/health", async (NpgsqlDataSource db) =>
{
    try
    {
        await using var conn = await db.OpenConnectionAsync();
        await conn.ExecuteScalarAsync<int>("SELECT 1");
        return Results.Ok(new { status = "healthy" });
    }
    catch { return Results.Json(new { status = "unhealthy" }, statusCode: 503); }
});

// "REGISTER": cadastra/registra um ramal
app.MapPost("/extensions", async (RegisterRequest req, CallService svc, CancellationToken ct) =>
{
    if (string.IsNullOrWhiteSpace(req.Number)) return Results.BadRequest(new { error = "number é obrigatório" });
    await svc.RegisterExtensionAsync(req.Number.Trim(), ct);
    return Results.Ok(new { number = req.Number.Trim(), registered = true });
});

// "INVITE": entrada assíncrona (R3) — responde 202 com o id; o cliente consulta o status depois
app.MapPost("/calls", async (CreateCallRequest req, CallService svc, CancellationToken ct) =>
{
    if (string.IsNullOrWhiteSpace(req.Caller) || string.IsNullOrWhiteSpace(req.Callee))
        return Results.BadRequest(new { error = "caller e callee são obrigatórios" });
    if (req.Caller.Trim() == req.Callee.Trim())
        return Results.BadRequest(new { error = "caller e callee devem ser diferentes" });

    // "audio": true aloca áudio num nó de mídia também para chamadas pela API (padrão false: carga sem softphones)
    var id = await svc.RequestCallAsync(req.Caller.Trim(), req.Callee.Trim(), req.Audio ?? false, ct);
    return Results.Accepted($"/calls/{id}", new { callId = id, status = CallStatus.Requested });
});

app.MapGet("/calls/{callId}", async (string callId, CallService svc, CancellationToken ct) =>
{
    var c = await svc.GetAsync(callId, ct);
    return c is null ? Results.NotFound() : Results.Ok(CallView.From(c));
});

// Respostas do destino (200 OK / 486 Busy-Reject / BYE)
app.MapPost("/calls/{callId}/answer", async (string callId, CallService svc, CancellationToken ct) =>
    ToResult(await svc.AnswerAsync(callId, ct)));
app.MapPost("/calls/{callId}/reject", async (string callId, CallService svc, CancellationToken ct) =>
    ToResult(await svc.RejectAsync(callId, ct)));
app.MapPost("/calls/{callId}/hangup", async (string callId, CallService svc, CancellationToken ct) =>
    ToResult(await svc.HangupAsync(callId, ct)));

app.Run();

static IResult ToResult(Transition t) => t switch
{
    Transition.Ok => Results.NoContent(),
    Transition.NotFound => Results.NotFound(),
    _ => Results.Conflict(new { error = "estado atual da chamada não permite esta operação" }),
};

public sealed record RegisterRequest(string? Number);
public sealed record CreateCallRequest(string? Caller, string? Callee, bool? Audio);

public sealed record CallView(string CallId, string Caller, string Callee, string Status, string? Outcome,
    string? FailureReason, DateTime StartedAt, DateTime? AnsweredAt, DateTime? EndedAt, AudioView? Audio)
{
    public static CallView From(CallRow c) =>
        new(c.CallId, c.Caller, c.Callee, c.Status, c.Outcome, c.FailureReason, c.StartedAt, c.AnsweredAt, c.EndedAt,
            c.Audio ? new AudioView(c.AudioNode, c.AudioHost, c.AudioPortA, c.AudioPortB) : null);
}

/// <summary>Sessão de áudio da chamada no nó de mídia: o chamador manda para host:portA, o destino para host:portB.</summary>
public sealed record AudioView(string? Node, string? Host, int? PortA, int? PortB);
