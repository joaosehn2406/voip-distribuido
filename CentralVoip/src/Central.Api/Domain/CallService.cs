using Central.Api.Config;
using Central.Api.Media;
using Central.Api.Messaging;
using Dapper;
using Npgsql;

namespace Central.Api.Domain;

public enum Transition { Ok, NotFound, Conflict }

public sealed class CallService(
    NpgsqlDataSource ds, IMediaClient media, IAudioRelay audio, CentralOptions options, ILogger<CallService> log)
{
    private sealed class ExtRow { public string Number { get; set; } = ""; public string Status { get; set; } = ""; }
    private sealed class PendingRelease
    {
        public string CallId { get; set; } = "";
        public string Kind { get; set; } = "";
        public string? Target { get; set; }
        public int Attempts { get; set; }
    }

    public async Task RegisterExtensionAsync(string number, CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        await conn.ExecuteAsync("INSERT INTO extensions (number) VALUES (@number) ON CONFLICT (number) DO NOTHING", new { number });
    }

    public async Task<string> RequestCallAsync(string caller, string callee, bool audio, CancellationToken ct)
    {
        var callId = $"call-{DateTime.UtcNow:yyyyMMdd}-{Guid.NewGuid():N}";
        await using var conn = await ds.OpenConnectionAsync(ct);
        await conn.ExecuteAsync("""
            INSERT INTO calls (call_id, caller, callee, status, correlation_id, started_at, audio)
            VALUES (@callId, @caller, @callee, 'requested', @corr, now(), @audio)
            """, new { callId, caller, callee, corr = Guid.NewGuid(), audio });
        return callId;
    }

    public async Task<CallRow?> GetAsync(string callId, CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        return await conn.QuerySingleOrDefaultAsync<CallRow>("SELECT * FROM calls WHERE call_id = @callId", new { callId });
    }

    public async Task<Transition> AnswerAsync(string callId, CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        var rows = await conn.ExecuteAsync("""
            UPDATE calls SET status = 'in_call', answered_at = now(), ring_deadline = NULL, updated_at = now()
            WHERE call_id = @callId AND status = 'ringing'
            """, new { callId });
        if (rows == 1) return Transition.Ok;
        return await ExistsAsync(conn, callId) ? Transition.Conflict : Transition.NotFound;
    }

    public Task<Transition> RejectAsync(string callId, CancellationToken ct) =>
        CompleteAsync(callId, [CallStatus.Ringing], CallOutcome.Rejected, ct);

    public Task<Transition> HangupAsync(string callId, CancellationToken ct) =>
        CompleteAsync(callId, [CallStatus.InCall, CallStatus.Ringing], outcome: null, ct);

    public async Task<Transition> CompleteAsync(string callId, string[] fromStatuses, string? outcome, CancellationToken ct)
    {
        bool releaseRamal;
        string? audioToRelease;
        await using (var conn = await ds.OpenConnectionAsync(ct))
        await using (var tx = await conn.BeginTransactionAsync(ct))
        {
            var call = await conn.QuerySingleOrDefaultAsync<CallRow>(
                "SELECT * FROM calls WHERE call_id = @callId FOR UPDATE", new { callId }, tx);
            if (call is null) return Transition.NotFound;
            if (!fromStatuses.Contains(call.Status)) return Transition.Conflict;

            outcome ??= call.Status == CallStatus.InCall ? CallOutcome.Answered : CallOutcome.Missed;
            call.Status = CallStatus.Completed;
            call.Outcome = outcome;
            call.EndedAt = await conn.ExecuteScalarAsync<DateTime>("SELECT clock_timestamp()", transaction: tx);
            if (outcome != CallOutcome.Answered) call.AnsweredAt = null;

            await conn.ExecuteAsync("""
                UPDATE calls SET status = 'completed', outcome = @Outcome, ended_at = @EndedAt,
                                 answered_at = @AnsweredAt, ring_deadline = NULL, updated_at = now()
                WHERE call_id = @CallId
                """, call, tx);
            await ReleaseExtensionsAsync(conn, tx, callId);

            releaseRamal = call.MediaSessionId is not null;
            audioToRelease = call.AudioNodeUrl;
            await RecordReleasesAsync(conn, tx, callId, releaseRamal, audioToRelease);

            var (messageId, body) = EventFactory.CallCompleted(call);
            await conn.ExecuteAsync(
                "INSERT INTO outbox (message_id, type, body) VALUES (@messageId, 'call.completed', @body)",
                new { messageId, body }, tx);
            await tx.CommitAsync(ct);
        }

        _ = ReleaseNowAsync(callId, releaseRamal, audioToRelease, $"chamada encerrada ({outcome})");
        log.LogInformation("Chamada {CallId} encerrada: {Outcome}", callId, outcome);
        return Transition.Ok;
    }

    public async Task<bool> FailAsync(string callId, string reason, string[] fromStatuses, CancellationToken ct)
    {
        string? audioToRelease;
        await using (var conn = await ds.OpenConnectionAsync(ct))
        await using (var tx = await conn.BeginTransactionAsync(ct))
        {
            var updated = (await conn.QueryAsync<string?>("""
                UPDATE calls SET status = 'failed', failure_reason = @reason, ring_deadline = NULL, updated_at = now()
                WHERE call_id = @callId AND status = ANY(@fromStatuses)
                RETURNING audio_node_url
                """, new { callId, reason, fromStatuses }, tx)).ToList();
            if (updated.Count == 0) return false;
            audioToRelease = updated[0];
            await ReleaseExtensionsAsync(conn, tx, callId);
            await RecordReleasesAsync(conn, tx, callId, releaseRamal: true, audioToRelease);
            await tx.CommitAsync(ct);
        }

        _ = ReleaseNowAsync(callId, releaseRamal: true, audioToRelease, $"chamada falhou ({reason})");
        log.LogWarning("Chamada {CallId} falhou ({Reason}); ramais liberados (compensação)", callId, reason);
        return true;
    }

    public async Task<(bool Handled, CallRow? Call)> ClaimAndReserveAsync(CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        await using var tx = await conn.BeginTransactionAsync(ct);

        var call = await conn.QuerySingleOrDefaultAsync<CallRow>("""
            SELECT * FROM calls WHERE status = 'requested' ORDER BY started_at LIMIT 1 FOR UPDATE SKIP LOCKED
            """, transaction: tx);
        if (call is null) return (false, null);

        var exts = (await conn.QueryAsync<ExtRow>(
            "SELECT number, status FROM extensions WHERE number = ANY(@nums) ORDER BY number FOR UPDATE",
            new { nums = new[] { call.Caller, call.Callee } }, tx)).ToDictionary(e => e.Number);

        string? failure =
            !exts.TryGetValue(call.Caller, out var c) ? "caller_not_registered" :
            !exts.TryGetValue(call.Callee, out var d) ? "callee_not_registered" :
            c.Status != "available" ? "caller_busy" :
            d.Status != "available" ? "callee_busy" : null;

        if (failure is not null)
        {
            await conn.ExecuteAsync(
                "UPDATE calls SET status = 'failed', failure_reason = @failure, updated_at = now() WHERE call_id = @CallId",
                new { failure, call.CallId }, tx);
            await tx.CommitAsync(ct);
            log.LogInformation("Chamada {CallId} recusada: {Reason}", call.CallId, failure);
            return (true, null);
        }

        await conn.ExecuteAsync(
            "UPDATE extensions SET status = 'busy', current_call_id = @CallId WHERE number = ANY(@nums)",
            new { call.CallId, nums = new[] { call.Caller, call.Callee } }, tx);
        await conn.ExecuteAsync(
            "UPDATE calls SET status = 'connecting', updated_at = now() WHERE call_id = @CallId", new { call.CallId }, tx);
        await tx.CommitAsync(ct);
        return (true, call);
    }

    public async Task<bool> MarkRingingAsync(string callId, string mediaSessionId, CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        var rows = await conn.ExecuteAsync("""
            UPDATE calls SET status = 'ringing', media_session_id = @mediaSessionId,
                             ring_deadline = now() + make_interval(secs => @secs), updated_at = now()
            WHERE call_id = @callId AND status = 'connecting'
            """, new { callId, mediaSessionId, secs = (double)options.RingTimeoutSeconds });
        return rows == 1;
    }

    public async Task<bool> SaveAudioAsync(string callId, AudioEndpoint endpoint, CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        return await conn.ExecuteAsync("""
            UPDATE calls SET audio_node = @Node, audio_node_url = @ControlUrl, audio_host = @Host,
                             audio_port_a = @PortA, audio_port_b = @PortB, updated_at = now()
            WHERE call_id = @callId AND status = 'connecting'
            """, new { callId, endpoint.Node, endpoint.ControlUrl, endpoint.Host, endpoint.PortA, endpoint.PortB }) == 1;
    }

    public async Task<int> SweepAsync(CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        var ringing = (await conn.QueryAsync<string>(
            "SELECT call_id FROM calls WHERE status = 'ringing' AND ring_deadline < now() LIMIT 20")).ToList();
        var stale = (await conn.QueryAsync<(string CallId, string Status)>("""
            SELECT call_id, status FROM calls WHERE status IN ('requested','connecting')
              AND updated_at < now() - make_interval(secs => @secs) LIMIT 20
            """, new { secs = (double)options.ConnectingStaleSeconds })).ToList();
        var abandoned = (await conn.QueryAsync<string>(
            "SELECT call_id FROM calls WHERE status = 'in_call' AND answered_at < now() - interval '1 hour' LIMIT 20")).ToList();

        var done = 0;
        foreach (var id in ringing)
            if (await CompleteAsync(id, [CallStatus.Ringing], CallOutcome.Missed, ct) == Transition.Ok) done++;
        foreach (var (id, status) in stale)
            if (await FailAsync(id, status == CallStatus.Requested ? "setup_timeout" : "connecting_timeout", [status], ct)) done++;
        foreach (var id in abandoned)
            if (await CompleteAsync(id, [CallStatus.InCall], CallOutcome.Answered, ct) == Transition.Ok) done++;
        return done + await RetryPendingReleasesAsync(ct);
    }

    public async Task<int> RetryPendingReleasesAsync(CancellationToken ct)
    {
        List<PendingRelease> due;
        await using (var conn = await ds.OpenConnectionAsync(ct))
        {
            due = (await conn.QueryAsync<PendingRelease>("""
                UPDATE pending_releases SET attempts = attempts + 1, next_attempt_at = now() + interval '30 seconds'
                WHERE (call_id, kind) IN (
                    SELECT call_id, kind FROM pending_releases WHERE next_attempt_at <= now()
                    ORDER BY next_attempt_at LIMIT 20 FOR UPDATE SKIP LOCKED)
                RETURNING call_id, kind, target, attempts
                """)).ToList();
        }

        var done = 0;
        foreach (var p in due)
        {
            try
            {
                if (p.Kind == "ramal") await media.ReleaseSessionAsync(p.CallId, ct);
                else if (p.Target is not null) await audio.ReleaseAsync(p.Target, p.CallId, "liberação pendente", ct);
                await using var conn = await ds.OpenConnectionAsync(ct);
                await conn.ExecuteAsync("DELETE FROM pending_releases WHERE call_id = @CallId AND kind = @Kind", p);
                log.LogInformation("Liberação pendente ({Kind}) da chamada {CallId} concluída na tentativa {Attempt}",
                    p.Kind, p.CallId, p.Attempts + 1);
                done++;
            }
            catch (Exception ex) when (!ct.IsCancellationRequested)
            {
                var wait = Math.Min(60, Math.Pow(2, Math.Min(p.Attempts, 6)));
                await using var conn = await ds.OpenConnectionAsync(ct);
                await conn.ExecuteAsync("""
                    UPDATE pending_releases SET next_attempt_at = now() + make_interval(secs => @wait), last_error = @error
                    WHERE call_id = @CallId AND kind = @Kind
                    """, new { wait, error = ex.Message, p.CallId, p.Kind });
                log.LogWarning("Liberação pendente ({Kind}) da chamada {CallId} falhou de novo ({Error}); próxima em {Wait:N0}s",
                    p.Kind, p.CallId, ex.Message, wait);
            }
        }
        return done;
    }

    private static Task ReleaseExtensionsAsync(NpgsqlConnection conn, NpgsqlTransaction tx, string callId) =>
        conn.ExecuteAsync(
            "UPDATE extensions SET status = 'available', current_call_id = NULL WHERE current_call_id = @callId",
            new { callId }, tx);

    private static async Task<bool> ExistsAsync(NpgsqlConnection conn, string callId) =>
        await conn.ExecuteScalarAsync<int>("SELECT count(*) FROM calls WHERE call_id = @callId", new { callId }) > 0;

    private static async Task RecordReleasesAsync(
        NpgsqlConnection conn, NpgsqlTransaction tx, string callId, bool releaseRamal, string? audioControlUrl)
    {
        if (releaseRamal)
            await conn.ExecuteAsync("""
                INSERT INTO pending_releases (call_id, kind, target, next_attempt_at)
                VALUES (@callId, 'ramal', NULL, now() + interval '15 seconds')
                ON CONFLICT (call_id, kind) DO NOTHING
                """, new { callId }, tx);
        if (audioControlUrl is not null)
            await conn.ExecuteAsync("""
                INSERT INTO pending_releases (call_id, kind, target, next_attempt_at)
                VALUES (@callId, 'audio', @audioControlUrl, now() + interval '15 seconds')
                ON CONFLICT (call_id, kind) DO UPDATE SET target = EXCLUDED.target
                """, new { callId, audioControlUrl }, tx);
    }

    private async Task ReleaseNowAsync(string callId, bool releaseRamal, string? audioControlUrl, string reason)
    {
        if (releaseRamal)
            await ReleaseAndSettleAsync(callId, "ramal", () => media.ReleaseSessionAsync(callId, CancellationToken.None));
        if (audioControlUrl is not null)
            await ReleaseAndSettleAsync(callId, "audio", () => audio.ReleaseAsync(audioControlUrl, callId, reason, CancellationToken.None));
    }

    private async Task ReleaseAndSettleAsync(string callId, string kind, Func<Task> release)
    {
        try
        {
            await release();
        }
        catch (Exception ex)
        {
            log.LogWarning("Falha ao liberar a sessão ({Kind}) da chamada {CallId} ({Error}); nova tentativa automática",
                kind, callId, ex.Message);
            await TryDbAsync(callId, kind, """
                UPDATE pending_releases SET next_attempt_at = now() + interval '2 seconds', last_error = @error
                WHERE call_id = @callId AND kind = @kind
                """, new { callId, kind, error = ex.Message });
            return;
        }
        await TryDbAsync(callId, kind, "DELETE FROM pending_releases WHERE call_id = @callId AND kind = @kind", new { callId, kind });
    }

    private async Task TryDbAsync(string callId, string kind, string sql, object args)
    {
        try
        {
            await using var conn = await ds.OpenConnectionAsync();
            await conn.ExecuteAsync(sql, args);
        }
        catch (Exception ex)
        {
            log.LogWarning("Não consegui atualizar a liberação pendente ({Kind}) da chamada {CallId} ({Error}); o sweep resolve",
                kind, callId, ex.Message);
        }
    }
}
