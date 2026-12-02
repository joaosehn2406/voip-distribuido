using Central.Api.Config;

namespace Central.Api.Media;

/// <summary>
/// Dependência lenta/instável (R5): abre a sessão de mídia entre os ramais.
/// Hoje é simulada; pode ser trocada por um cliente HTTP do serviço de mídia real.
/// </summary>
public interface IMediaClient
{
    Task<string> OpenSessionAsync(string callId, string caller, string callee, CancellationToken ct);

    /// <summary>Idempotente: liberar uma sessão inexistente não é erro.</summary>
    Task ReleaseSessionAsync(string callId, CancellationToken ct);
}

/// <param name="reason">Motivo gravado na chamada (failure_reason); o proxy SIP o traduz no código de erro.</param>
public sealed class MediaUnavailableException(string message, string reason = "media_failure") : Exception(message)
{
    public string Reason => reason;
}

public sealed class SimulatedMediaClient(CentralOptions options, ILogger<SimulatedMediaClient> log) : IMediaClient
{
    public async Task<string> OpenSessionAsync(string callId, string caller, string callee, CancellationToken ct)
    {
        await Task.Delay(options.MediaLatencyMs, ct);
        if (Random.Shared.NextDouble() < options.MediaFailureRate)
            throw new MediaUnavailableException($"Falha simulada do serviço de mídia (taxa {options.MediaFailureRate:P0}).");
        var session = $"media-{callId}";
        log.LogInformation("Sessão de mídia {Session} aberta para {Caller}->{Callee}", session, caller, callee);
        return session;
    }

    public Task ReleaseSessionAsync(string callId, CancellationToken ct)
    {
        log.LogInformation("Sessão de mídia da chamada {CallId} liberada", callId);
        return Task.CompletedTask;
    }
}
