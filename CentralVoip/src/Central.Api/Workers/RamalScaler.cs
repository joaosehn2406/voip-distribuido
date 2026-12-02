using Amazon.ECS;
using DescribeServicesRequest = Amazon.ECS.Model.DescribeServicesRequest;
using UpdateServiceRequest = Amazon.ECS.Model.UpdateServiceRequest;
using Central.Api.Config;
using Dapper;
using Npgsql;

namespace Central.Api.Workers;

public sealed class RamalScaler(NpgsqlDataSource ds, IAmazonECS ecs, CentralOptions options, ILogger<RamalScaler> log)
    : BackgroundService
{
    private const long LeaderLock = 727002;

    protected override async Task ExecuteAsync(CancellationToken ct)
    {
        if (!options.RamalScalerEnabled) return;
        log.LogInformation("Escala do Ramal ligada: {Service} no {Cluster}, {Min} a {Max} réplicas, {Per} chamada(s) por réplica",
            options.RamalScalerService, options.RamalScalerCluster, options.RamalScalerMin, options.RamalScalerMax,
            options.RamalScalerCallsPerTask);

        while (!ct.IsCancellationRequested)
        {
            try
            {
                await using var conn = await ds.OpenConnectionAsync(ct);
                if (!await conn.ExecuteScalarAsync<bool>("SELECT pg_try_advisory_lock(@k)", new { k = LeaderLock }))
                {
                    await Task.Delay(options.RamalScalerIntervalMs * 5, ct);
                    continue;
                }
                log.LogInformation("Esta réplica passou a decidir a escala do Ramal");
                await LeadAsync(conn, ct);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
            catch (Exception ex)
            {
                log.LogWarning("Escala do Ramal: {Error}; tentando de novo", ex.Message);
                try { await Task.Delay(5000, ct); } catch (OperationCanceledException) { }
            }
        }
    }

    private async Task LeadAsync(NpgsqlConnection conn, CancellationToken ct)
    {
        DateTime? lowSince = null;
        while (!ct.IsCancellationRequested)
        {
            var active = await conn.ExecuteScalarAsync<int>(
                "SELECT count(*) FROM calls WHERE status IN ('requested','connecting','ringing','in_call')");
            var wanted = Desired(active, options.RamalScalerCallsPerTask, options.RamalScalerMin, options.RamalScalerMax);
            var current = await CurrentAsync(ct);

            if (wanted > current)
            {
                await SetAsync(wanted, $"{active} chamada(s) em andamento", ct);
                lowSince = null;
            }
            else if (wanted < current)
            {
                lowSince ??= DateTime.UtcNow;
                if (DateTime.UtcNow - lowSince >= TimeSpan.FromSeconds(options.RamalScalerScaleInSeconds))
                {
                    await SetAsync(wanted, $"{active} chamada(s) em andamento há {options.RamalScalerScaleInSeconds}s", ct);
                    lowSince = null;
                }
            }
            else lowSince = null;

            await Task.Delay(options.RamalScalerIntervalMs, ct);
        }
    }

    public static int Desired(int activeCalls, int perTask, int min, int max) =>
        Math.Clamp((int)Math.Ceiling(activeCalls / (double)Math.Max(1, perTask)), min, max);

    private async Task<int> CurrentAsync(CancellationToken ct)
    {
        var resp = await ecs.DescribeServicesAsync(new DescribeServicesRequest
        {
            Cluster = options.RamalScalerCluster,
            Services = [options.RamalScalerService],
        }, ct);
        return resp.Services is { Count: > 0 } s ? s[0].DesiredCount ?? options.RamalScalerMin : options.RamalScalerMin;
    }

    private async Task SetAsync(int desired, string why, CancellationToken ct)
    {
        await ecs.UpdateServiceAsync(new UpdateServiceRequest
        {
            Cluster = options.RamalScalerCluster,
            Service = options.RamalScalerService,
            DesiredCount = desired,
        }, ct);
        log.LogInformation("Ramal escalado para {Desired} réplica(s): {Why}", desired, why);
    }
}
