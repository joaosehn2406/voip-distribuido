using Amazon.SimpleNotificationService;
using Amazon.SimpleNotificationService.Model;
using Amazon.SQS;
using Amazon.SQS.Model;
using Central.Api.Config;
using Dapper;
using Npgsql;

namespace Central.Api.Workers;

public sealed class OutboxPublisher(
    NpgsqlDataSource ds, IAmazonSQS sqs, IAmazonSimpleNotificationService sns, CentralOptions options,
    ILogger<OutboxPublisher> log)
    : BackgroundService
{
    private sealed class OutboxRow
    {
        public Guid MessageId { get; set; }
        public string Type { get; set; } = "";
        public string Body { get; set; } = "";
    }

    private string? _queueUrl;

    protected override async Task ExecuteAsync(CancellationToken ct)
    {
        log.LogInformation(options.SnsTopicArn is { } topic
            ? "Outbox publicando no tópico {Destination} (fanout para os serviços inscritos)"
            : "Outbox publicando direto na fila {Destination}", options.SnsTopicArn ?? options.SqsQueueUrl ?? options.SqsQueueName);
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
                delay += TimeSpan.FromMilliseconds(Random.Shared.Next(0, 500));
                log.LogWarning("Broker/banco indisponível ({Error}); nova tentativa em {Delay:N1}s", ex.Message, delay.TotalSeconds);
                _queueUrl = null;
                try { await Task.Delay(delay, ct); } catch (OperationCanceledException) { }
            }
        }
    }

    private async Task<int> PublishBatchAsync(CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        await using var tx = await conn.BeginTransactionAsync(ct);

        var rows = (await conn.QueryAsync<OutboxRow>("""
            SELECT message_id, type, body FROM outbox WHERE published_at IS NULL
            ORDER BY created_at LIMIT @n FOR UPDATE SKIP LOCKED
            """, new { n = options.OutboxBatchSize }, tx)).ToList();
        if (rows.Count == 0) return 0;

        foreach (var row in rows)
        {
            await PublishAsync(row, ct);
            await conn.ExecuteAsync(
                "UPDATE outbox SET published_at = now() WHERE message_id = @MessageId", row, tx);
            log.LogInformation("Evento {MessageId} publicado", row.MessageId);
        }
        await tx.CommitAsync(ct);
        return rows.Count;
    }

    private async Task PublishAsync(OutboxRow row, CancellationToken ct)
    {
        if (options.SnsTopicArn is { } topic)
        {
            await sns.PublishAsync(new PublishRequest
            {
                TopicArn = topic,
                Message = row.Body,
                MessageAttributes = new Dictionary<string, Amazon.SimpleNotificationService.Model.MessageAttributeValue>
                {
                    ["type"] = new() { DataType = "String", StringValue = row.Type },
                },
            }, ct);
            return;
        }
        var url = await QueueUrlAsync(ct);
        await sqs.SendMessageAsync(new SendMessageRequest { QueueUrl = url, MessageBody = row.Body }, ct);
    }

    private async Task<string> QueueUrlAsync(CancellationToken ct)
    {
        if (options.SqsQueueUrl is { } fixedUrl) return fixedUrl;
        return _queueUrl ??= (await sqs.GetQueueUrlAsync(options.SqsQueueName, ct)).QueueUrl;
    }
}
