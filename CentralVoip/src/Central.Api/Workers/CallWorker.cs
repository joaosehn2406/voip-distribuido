using Central.Api.Config;
using Central.Api.Domain;
using Central.Api.Media;

namespace Central.Api.Workers;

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
        var mediaTask = media.OpenSessionAsync(call.CallId, call.Caller, call.Callee, CancellationToken.None);
        var finished = await Task.WhenAny(mediaTask, Task.Delay(options.MediaTimeoutMs, ct));

        if (ct.IsCancellationRequested) return;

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

            AudioEndpoint? audioEndpoint = null;
            if (call.Audio && audio.Enabled)
            {
                audioEndpoint = await AllocateAudioAsync(call, ct);
                if (audioEndpoint is null) return;
            }

            if (!await calls.MarkRingingAsync(call.CallId, session, CancellationToken.None))
            {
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
            return null;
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
