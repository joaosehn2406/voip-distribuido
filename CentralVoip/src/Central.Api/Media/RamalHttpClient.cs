namespace Central.Api.Media;

/// <summary>
/// Cliente do Serviço de Ramal (Java), usado no lugar da mídia simulada quando RAMAL_SERVICE_URL está definido.
/// Abrir a sessão = o ramal autoriza e reserva a chamada (passo da saga).
/// Liberar = compensação, idempotente.
/// Qualquer recusa (ramal inexistente, bloqueado, ocupado) ou indisponibilidade vira MediaUnavailableException,
/// e o CallWorker compensa exatamente como já fazia com a mídia simulada.
/// </summary>
public sealed class RamalHttpClient(IHttpClientFactory httpFactory, ILogger<RamalHttpClient> log) : IMediaClient
{
    public const string HttpClientName = "ramal";

    public async Task<string> OpenSessionAsync(string callId, string caller, string callee, CancellationToken ct)
    {
        var http = httpFactory.CreateClient(HttpClientName);
        HttpResponseMessage response;
        try
        {
            response = await http.PostAsJsonAsync("sessions", new RamalOpenRequest(callId, caller, callee), ct);
        }
        catch (HttpRequestException ex)
        {
            throw new MediaUnavailableException($"Serviço de ramal indisponível: {ex.Message}");
        }
        catch (TaskCanceledException) when (!ct.IsCancellationRequested)
        {
            throw new MediaUnavailableException("Serviço de ramal não respondeu a tempo.");
        }

        using (response)
        {
            if (response.IsSuccessStatusCode)
            {
                var body = await response.Content.ReadFromJsonAsync<RamalSessionResponse>(ct);
                var session = body?.SessionId ?? $"ramal-{callId}";
                log.LogInformation("Ramal autorizou {Caller}->{Callee} (chamada {CallId}, sessão {Session})",
                    caller, callee, callId, session);
                return session;
            }

            var detail = await response.Content.ReadAsStringAsync(ct);
            throw new MediaUnavailableException(
                $"Ramal recusou a chamada {callId} ({(int)response.StatusCode}): {detail}");
        }
    }

    public async Task ReleaseSessionAsync(string callId, CancellationToken ct)
    {
        var http = httpFactory.CreateClient(HttpClientName);
        // Compensação: prazo curto. Se o ramal estiver fora, a liberação vira pendência e o sweep tenta de novo.
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(5));
        using var response = await http.DeleteAsync($"sessions/{Uri.EscapeDataString(callId)}", timeout.Token);
        response.EnsureSuccessStatusCode();
        log.LogInformation("Sessão da chamada {CallId} liberada no serviço de ramal", callId);
    }
}

internal sealed record RamalOpenRequest(string CallId, string Caller, string Callee);

internal sealed record RamalSessionResponse(string? SessionId);
