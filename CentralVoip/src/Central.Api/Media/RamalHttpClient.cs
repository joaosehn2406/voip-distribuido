using System.Net;
namespace Central.Api.Media;

public sealed class RamalHttpClient(IHttpClientFactory httpFactory, ILogger<RamalHttpClient> log) : IMediaClient
{
    public const string HttpClientName = "ramal";

    public async Task<string> OpenSessionAsync(string callId, string caller, string callee, CancellationToken ct)
    {
        var http = httpFactory.CreateClient(HttpClientName);
        for (var attempt = 1; ; attempt++)
        {
            HttpResponseMessage response;
            try
            {
                response = await http.PostAsJsonAsync("sessions", new RamalOpenRequest(callId, caller, callee), ct);
            }
            catch (HttpRequestException ex) when (attempt < MaxAttempts)
            {
                log.LogDebug("Ramal sem resposta para {CallId} ({Error}); tentativa {Attempt}", callId, ex.Message, attempt);
                await Task.Delay(RetryDelay * attempt, ct);
                continue;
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

                if ((response.StatusCode is HttpStatusCode.BadGateway or HttpStatusCode.GatewayTimeout) && attempt < MaxAttempts && !ct.IsCancellationRequested)
                {
                    log.LogDebug("Balanceador respondeu {Status} para {CallId}; tentativa {Attempt}",
                        (int)response.StatusCode, callId, attempt);
                    await Task.Delay(RetryDelay * attempt, ct);
                    continue;
                }

                var detail = await response.Content.ReadAsStringAsync(ct);
                var reason = response.StatusCode switch
                {
                    HttpStatusCode.NotFound => "extension_not_found",
                    HttpStatusCode.Forbidden => "extension_blocked",
                    HttpStatusCode.Conflict => "extension_busy",
                    _ => "media_failure",
                };
                throw new MediaUnavailableException(
                    $"Ramal recusou a chamada {callId} ({(int)response.StatusCode}): {detail}", reason);
            }
        }
    }

    private const int MaxAttempts = 5;
    private static readonly TimeSpan RetryDelay = TimeSpan.FromMilliseconds(100);

    public async Task ReleaseSessionAsync(string callId, CancellationToken ct)
    {
        var http = httpFactory.CreateClient(HttpClientName);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(5));
        using var response = await http.DeleteAsync($"sessions/{Uri.EscapeDataString(callId)}", timeout.Token);
        response.EnsureSuccessStatusCode();
        log.LogInformation("Sessão da chamada {CallId} liberada no serviço de ramal", callId);
    }
}

internal sealed record RamalOpenRequest(string CallId, string Caller, string Callee);

internal sealed record RamalSessionResponse(string? SessionId);
