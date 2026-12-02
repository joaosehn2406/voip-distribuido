using System.Net;
using System.Net.Http.Json;
using Central.Api.Config;

namespace Central.Api.Media;

public sealed record AudioEndpoint(string Node, string ControlUrl, string Host, int PortA, int PortB);

public sealed class AudioUnavailableException(string message) : Exception(message);

public interface IAudioRelay
{
    bool Enabled { get; }

    Task<AudioEndpoint> AllocateAsync(string callId, Func<AudioEndpoint, Task<bool>> onAllocated, CancellationToken ct);

    Task ReleaseAsync(string controlUrl, string callId, string reason, CancellationToken ct);
}

public sealed class DisabledAudioRelay : IAudioRelay
{
    public bool Enabled => false;

    public Task<AudioEndpoint> AllocateAsync(string callId, Func<AudioEndpoint, Task<bool>> onAllocated, CancellationToken ct) =>
        throw new InvalidOperationException("Áudio pelos nós de mídia desligado (AUDIO_RELAY_ENABLED).");

    public Task ReleaseAsync(string controlUrl, string callId, string reason, CancellationToken ct) => Task.CompletedTask;
}

public sealed class MediaNodeAudioRelay(
    IMediaNodeDirectory directory, IHttpClientFactory httpFactory, CentralOptions opt, ILogger<MediaNodeAudioRelay> log)
    : IAudioRelay
{
    public const string HttpClientName = "media-nodes";

    public static readonly TimeSpan NodeTimeout = TimeSpan.FromSeconds(2);

    public bool Enabled => true;

    public async Task<AudioEndpoint> AllocateAsync(string callId, Func<AudioEndpoint, Task<bool>> onAllocated, CancellationToken ct)
    {
        var all = await directory.ScanAsync(ct);
        var candidates = MediaNodeSelector.Rank(all, DateTimeOffset.UtcNow, TimeSpan.FromSeconds(opt.AudioNodeStaleSeconds));
        if (candidates.Count == 0)
            throw new AudioUnavailableException(
                $"Nenhum nó de mídia vivo com portas livres em {opt.AudioNodesTable} ({all.Count} nó(s) na tabela)");

        var http = httpFactory.CreateClient(HttpClientName);
        var refused = new List<string>();
        foreach (var node in candidates)
        {
            var endpoint = await TryAllocateAsync(http, node, callId, refused, ct);
            if (endpoint is null) continue;

            log.LogInformation("Chamada {CallId}: áudio no {Node} ({Free} portas livres no último heartbeat), " +
                               "chamador -> {Host}:{PortA}, destino -> {Host}:{PortB}",
                callId, node.NodeId, node.FreePorts, endpoint.Host, endpoint.PortA, endpoint.Host, endpoint.PortB);

            if (!await onAllocated(endpoint))
            {
                await ReleaseAsync(endpoint.ControlUrl, callId, "chamada encerrada enquanto o áudio era alocado", CancellationToken.None);
                throw new AudioUnavailableException($"A chamada {callId} terminou enquanto o áudio era alocado.");
            }
            return endpoint;
        }

        throw new AudioUnavailableException($"Nenhum nó de mídia aceitou a chamada {callId}: {string.Join("; ", refused)}");
    }

    private async Task<AudioEndpoint?> TryAllocateAsync(HttpClient http, MediaNode node, string callId, List<string> refused, CancellationToken ct)
    {
        try
        {
            using var put = new HttpRequestMessage(HttpMethod.Put, SessionUri(node.ControlUrl, callId));
            put.Headers.Add("X-Request-Deadline",
                DateTimeOffset.UtcNow.Add(NodeTimeout).ToUnixTimeMilliseconds().ToString(System.Globalization.CultureInfo.InvariantCulture));
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeout.CancelAfter(NodeTimeout);
            using var response = await http.SendAsync(put, timeout.Token);
            if (!response.IsSuccessStatusCode)
            {
                refused.Add($"{node.NodeId}: HTTP {(int)response.StatusCode}");
                log.LogWarning("Nó {Node} recusou a chamada {CallId} ({Status}); tentando o próximo",
                    node.NodeId, callId, (int)response.StatusCode);
                return null;
            }
            var body = await response.Content.ReadFromJsonAsync<NodeSession>(ct)
                ?? throw new AudioUnavailableException($"Resposta vazia do nó {node.NodeId}");
            return new AudioEndpoint(node.NodeId, node.ControlUrl, body.Host ?? node.Host, body.PortA, body.PortB);
        }
        catch (Exception ex) when (ex is HttpRequestException or AudioUnavailableException or System.Text.Json.JsonException
                                       or OperationCanceledException)
        {
            if (ex is not HttpRequestException { HttpRequestError: HttpRequestError.ConnectionError }) CancelAmbiguous(node, callId);
            if (ex is OperationCanceledException && ct.IsCancellationRequested) throw;
            refused.Add($"{node.NodeId}: {ex.Message}");
            log.LogWarning("Nó {Node} indisponível para a chamada {CallId} ({Error}); tentando o próximo",
                node.NodeId, callId, ex.Message);
            return null;
        }
    }

    private void CancelAmbiguous(MediaNode node, string callId) => _ = Task.Run(async () =>
    {
        for (var attempt = 1; ; attempt++)
        {
            try
            {
                await ReleaseAsync(node.ControlUrl, callId, "alocação sem resposta a tempo (cancelamento)", CancellationToken.None);
                return;
            }
            catch (Exception ex) when (attempt < 6)
            {
                log.LogDebug("Cancelamento da alocação de {CallId} no {Node} falhou ({Error}); tentativa {Attempt}",
                    callId, node.NodeId, ex.Message, attempt);
                await Task.Delay(TimeSpan.FromSeconds(Math.Min(30, 2 << attempt)));
            }
            catch (Exception ex)
            {
                log.LogWarning("Não consegui cancelar a alocação de {CallId} no {Node} ({Error}); o nó a libera por inatividade",
                    callId, node.NodeId, ex.Message);
                return;
            }
        }
    });

    public async Task ReleaseAsync(string controlUrl, string callId, string reason, CancellationToken ct)
    {
        var http = httpFactory.CreateClient(HttpClientName);
        using var response = await http.DeleteAsync(SessionUri(controlUrl, callId), ct);
        if (response.StatusCode != HttpStatusCode.NotFound) response.EnsureSuccessStatusCode();
        log.LogInformation("Sessão de áudio da chamada {CallId} liberada em {Node} ({Reason})", callId, controlUrl, reason);
    }

    private static Uri SessionUri(string controlUrl, string callId) =>
        new($"{controlUrl.TrimEnd('/')}/sessions/{Uri.EscapeDataString(callId)}");

    private sealed record NodeSession(string? Node, string? Host, int PortA, int PortB);
}
