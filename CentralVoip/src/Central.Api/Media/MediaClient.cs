using Central.Api.Config;

namespace Central.Api.Media;

public interface IMediaClient
{
    Task<string> OpenSessionAsync(string callId, string caller, string callee, CancellationToken ct);

    Task ReleaseSessionAsync(string callId, CancellationToken ct);
}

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
