using System.Net;
using System.Net.Http.Json;
using Central.Api.Config;

namespace Central.Api.Media;

/// <summary>Para onde os ramais mandam o áudio de uma chamada: o nó de mídia escolhido e as duas pernas da sessão.</summary>
/// <param name="Node">Nó de mídia (media-1, media-2...).</param>
/// <param name="ControlUrl">API de controle do nó (para liberar a sessão de qualquer réplica).</param>
/// <param name="PortA">Porta UDP (RTP; RTCP na seguinte) para onde o CHAMADOR envia.</param>
/// <param name="PortB">Porta UDP (RTP; RTCP na seguinte) para onde o DESTINO envia.</param>
public sealed record AudioEndpoint(string Node, string ControlUrl, string Host, int PortA, int PortB);

public sealed class AudioUnavailableException(string message) : Exception(message);

/// <summary>
/// Áudio pelos nós de mídia (media-1, media-2): relays RTP persistentes, cada um com a sua faixa de portas UDP.
/// Mais um passo da saga do CallWorker, com compensação (liberar a sessão no nó) se a chamada falhar ou terminar.
/// </summary>
public interface IAudioRelay
{
    bool Enabled { get; }

    /// <summary>
    /// Escolhe o nó com mais portas livres (Scan na tabela media-nodes) e abre a sessão da chamada nele.
    /// <paramref name="onAllocated"/> grava a sessão no banco: daí em diante qualquer réplica consegue liberá-la.
    /// Se devolver false, a chamada já acabou e a sessão é liberada na hora.
    /// </summary>
    Task<AudioEndpoint> AllocateAsync(string callId, Func<AudioEndpoint, Task<bool>> onAllocated, CancellationToken ct);

    /// <summary>Idempotente: liberar uma sessão que não existe mais não é erro.</summary>
    Task ReleaseAsync(string controlUrl, string callId, string reason, CancellationToken ct);
}

/// <summary>AUDIO_RELAY_ENABLED desligado: o áudio vai direto entre os ramais.</summary>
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

    /// <summary>Prazo de cada PUT num nó. O nó recusa (410) o pedido que chegar depois disso: sem sessão órfã.</summary>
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

    /// <summary>PUT /sessions/{callId} no nó. null = nó cheio ou fora do ar (a Central tenta o próximo).</summary>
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
                // Recusa explícita (503 sem portas, 410 prazo/compensada): o nó não alocou nada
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
            // Sem resposta válida NÃO quer dizer que o nó não alocou (a resposta pode ter se perdido no caminho).
            // Cancela essa tentativa no nó: o DELETE deixa uma marca lá, então nem um PUT atrasado reabre a sessão.
            // Só conexão recusada/sem rota garante que o pedido nem saiu.
            if (ex is not HttpRequestException { HttpRequestError: HttpRequestError.ConnectionError }) CancelAmbiguous(node, callId);
            if (ex is OperationCanceledException && ct.IsCancellationRequested) throw;
            refused.Add($"{node.NodeId}: {ex.Message}");
            log.LogWarning("Nó {Node} indisponível para a chamada {CallId} ({Error}); tentando o próximo",
                node.NodeId, callId, ex.Message);
            return null;
        }
    }

    /// <summary>
    /// Alocação ambígua (prazo estourou, conexão caiu, resposta ilegível): DELETE em segundo plano, com algumas
    /// tentativas (o nó pode estar congelado). Se nada disso chegar, o nó ainda recusa o PUT vencido (410) e
    /// libera sozinho a sessão sem áudio (IDLE_TIMEOUT_SECONDS).
    /// </summary>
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
