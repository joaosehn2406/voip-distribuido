using Central.Api.Config;
using Central.Api.Domain;
using Central.Api.Media;

namespace Central.Api.Workers;

/// <summary>
/// Processa chamadas aceitas pela API: reserva ramais → abre mídia (dependência instável) → aloca o áudio num nó
/// de mídia (se a chamada quer áudio) → toca. Se um passo falha ou demora, compensa os anteriores (libera ramais,
/// sessão no ramal e sessão no nó de mídia). Pode rodar em N réplicas (R4).
/// </summary>
public sealed class CallWorker(
    CallService calls, IMediaClient media, IAudioRelay audio, CentralOptions options, ILogger<CallWorker> log)
    : BackgroundService
{
    private const int Concurrency = 4;

    protected override Task ExecuteAsync(CancellationToken stoppingToken) =>
        Task.WhenAll(Enumerable.Range(0, Concurrency).Select(i => LoopAsync(i == 0, stoppingToken)));

    private async Task LoopAsync(bool doSweeps, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                var worked = false;
                var (handled, call) = await calls.ClaimAndReserveAsync(ct);
                worked |= handled;
                if (call is not null) await ConnectAsync(call, ct);
                if (doSweeps) worked |= await calls.SweepAsync(ct) > 0;
                if (!worked) await Task.Delay(options.PollIntervalMs, ct);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
            catch (Exception ex)
            {
                log.LogError(ex, "Erro no worker de chamadas; tentando novamente");
                try { await Task.Delay(2000, ct); } catch (OperationCanceledException) { }
            }
        }
    }

    private async Task ConnectAsync(CallRow call, CancellationToken ct)
    {
        // A chamada à mídia não é cancelada no timeout: se ela responder tarde, tratamos o resultado atrasado (F7).
        var mediaTask = media.OpenSessionAsync(call.CallId, call.Caller, call.Callee, CancellationToken.None);
        var finished = await Task.WhenAny(mediaTask, Task.Delay(options.MediaTimeoutMs, ct));

        if (ct.IsCancellationRequested) return; // desligando: o sweep recupera a chamada 'connecting'

        if (finished != mediaTask)
        {
            log.LogWarning("Mídia excedeu {Timeout}ms na chamada {CallId}", options.MediaTimeoutMs, call.CallId);
            await calls.FailAsync(call.CallId, "media_timeout", [CallStatus.Connecting], CancellationToken.None);
            _ = mediaTask.ContinueWith(async t =>
            {
                if (t.IsCompletedSuccessfully)
                {
                    log.LogWarning("Resposta tardia da mídia para {CallId}: compensando (liberando sessão)", call.CallId);
                    await media.ReleaseSessionAsync(call.CallId, CancellationToken.None);
                }
            }, TaskScheduler.Default);
            return;
        }

        try
        {
            var session = await mediaTask;

            // Áudio: sessão no nó de mídia com mais portas livres (só para chamadas com áudio).
            AudioEndpoint? audioEndpoint = null;
            if (call.Audio && audio.Enabled)
            {
                audioEndpoint = await AllocateAudioAsync(call, ct);
                if (audioEndpoint is null) return; // falhou e já foi compensada (ou a réplica está desligando)
            }

            if (!await calls.MarkRingingAsync(call.CallId, session, CancellationToken.None))
            {
                // Outro caminho (ex.: sweep) já encerrou a chamada: a sessão recém-criada precisa ser desfeita.
                await media.ReleaseSessionAsync(call.CallId, CancellationToken.None);
                if (audioEndpoint is not null)
                    await audio.ReleaseAsync(audioEndpoint.ControlUrl, call.CallId, "chamada já encerrada", CancellationToken.None);
            }
        }
        catch (Exception ex)
        {
            log.LogWarning(ex, "Falha da mídia na chamada {CallId}", call.CallId);
            var reason = ex is MediaUnavailableException m ? m.Reason : "media_failure";
            await calls.FailAsync(call.CallId, reason, [CallStatus.Connecting], CancellationToken.None);
        }
    }

    /// <summary>
    /// Passo da saga: Scan na tabela media-nodes, escolhe o nó com mais portas livres e abre a sessão nele
    /// (AUDIO_START_TIMEOUT_MS). Falha ou demora → FailAsync, que libera os ramais, a sessão no ramal e a sessão
    /// no nó (se já foi gravada). Se o PUT for cortado no meio e a sessão abrir mesmo assim, o nó a libera
    /// sozinho por inatividade.
    /// </summary>
    private async Task<AudioEndpoint?> AllocateAudioAsync(CallRow call, CancellationToken ct)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(options.AudioStartTimeoutMs);
        try
        {
            return await audio.AllocateAsync(call.CallId,
                endpoint => calls.SaveAudioAsync(call.CallId, endpoint, CancellationToken.None), timeout.Token);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            return null; // desligando: o sweep compensa a chamada presa em 'connecting' (F2)
        }
        catch (OperationCanceledException)
        {
            log.LogWarning("Nenhum nó de mídia alocou o áudio em {Timeout}ms na chamada {CallId}",
                options.AudioStartTimeoutMs, call.CallId);
            await calls.FailAsync(call.CallId, "audio_timeout", [CallStatus.Connecting], CancellationToken.None);
        }
        catch (Exception ex)
        {
            log.LogWarning(ex, "Falha ao alocar o áudio da chamada {CallId}", call.CallId);
            await calls.FailAsync(call.CallId, "audio_failure", [CallStatus.Connecting], CancellationToken.None);
        }
        return null;
    }
}
