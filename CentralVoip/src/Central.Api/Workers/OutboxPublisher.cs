using Amazon.SQS;
using Amazon.SQS.Model;
using Central.Api.Config;
using Dapper;
using Npgsql;

namespace Central.Api.Workers;

/// <summary>
/// Drena a outbox para o SQS. At-least-once: se publicar e cair antes do commit, a mensagem sai de novo
/// com o MESMO messageId (a Auditoria deduplica). Com o broker fora do ar, tenta de novo com backoff (R6, F6).
/// </summary>
public sealed class OutboxPublisher(NpgsqlDataSource ds, IAmazonSQS sqs, CentralOptions options, ILogger<OutboxPublisher> log)
    : BackgroundService
{
    private sealed class OutboxRow { public Guid MessageId { get; set; } public string Body { get; set; } = ""; }

    private string? _queueUrl;

    protected override async Task ExecuteAsync(CancellationToken ct)
    {
        var failures = 0;
        while (!ct.IsCancellationRequested)
        {
            try
            {
                var sent = await PublishBatchAsync(ct);
                if (failures > 0) log.LogInformation("Publicação na fila restabelecida");
                failures = 0;
                if (sent == 0) await Task.Delay(options.PollIntervalMs, ct);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
            catch (Exception ex)
            {
                failures++;
                var delay = TimeSpan.FromSeconds(Math.Min(30, Math.Pow(2, Math.Min(failures, 5))));
                delay += TimeSpan.FromMilliseconds(Random.Shared.Next(0, 500)); // jitter
                log.LogWarning("Broker/banco indisponível ({Error}); nova tentativa em {Delay:N1}s", ex.Message, delay.TotalSeconds);
                _queueUrl = null; // força resolver a fila de novo (pode ter sido recriada)
                try { await Task.Delay(delay, ct); } catch (OperationCanceledException) { }
            }
        }
    }

    private async Task<int> PublishBatchAsync(CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        await using var tx = await conn.BeginTransactionAsync(ct);

        var rows = (await conn.QueryAsync<OutboxRow>("""
            SELECT message_id, body FROM outbox WHERE published_at IS NULL
            ORDER BY created_at LIMIT @n FOR UPDATE SKIP LOCKED
            """, new { n = options.OutboxBatchSize }, tx)).ToList();
        if (rows.Count == 0) return 0;

        var url = await QueueUrlAsync(ct);
        foreach (var row in rows)
        {
            await sqs.SendMessageAsync(new SendMessageRequest { QueueUrl = url, MessageBody = row.Body }, ct);
            await conn.ExecuteAsync(
                "UPDATE outbox SET published_at = now(), attempts = attempts + 1 WHERE message_id = @MessageId", row, tx);
            log.LogInformation("Evento {MessageId} publicado", row.MessageId);
        }
        await tx.CommitAsync(ct);
        return rows.Count;
    }

    private async Task<string> QueueUrlAsync(CancellationToken ct)
    {
        if (options.SqsQueueUrl is { } fixedUrl) return fixedUrl;
        return _queueUrl ??= (await sqs.GetQueueUrlAsync(options.SqsQueueName, ct)).QueueUrl;
    }
}
