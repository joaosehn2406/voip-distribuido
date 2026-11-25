using System.Text.Json;
using System.Text.Json.Serialization;
using Central.Api.Domain;

namespace Central.Api.Messaging;

/// <summary>Monta o evento call.completed v1 (contracts/call.completed.v1.schema.json).</summary>
public static class EventFactory
{
    public static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull, // campos opcionais são omitidos, nunca null
    };

    public sealed record Envelope(Guid MessageId, Guid CorrelationId, string Type, int Version, string OccurredAt, CallCompletedPayload Payload);

    public sealed record CallCompletedPayload(
        string CallId, string Caller, string Callee,
        string StartedAt, string? AnsweredAt, string EndedAt,
        int DurationSeconds, string Status);

    public static string Ts(DateTime utc) => DateTime.SpecifyKind(utc, DateTimeKind.Utc).ToString("yyyy-MM-dd'T'HH:mm:ss.ffffff'Z'");

    /// <summary>Duração = segundos de conversa (endedAt - answeredAt, arredondado para baixo); 0 se não atendida.</summary>
    public static int DurationSeconds(CallRow call)
    {
        if (call.Outcome != CallOutcome.Answered || call.AnsweredAt is null || call.EndedAt is null) return 0;
        var secs = (call.EndedAt.Value - call.AnsweredAt.Value).TotalSeconds;
        return secs <= 0 ? 0 : (int)Math.Floor(secs);
    }

    public static (Guid MessageId, string Body) CallCompleted(CallRow call)
    {
        if (call.Outcome is null || call.EndedAt is null)
            throw new InvalidOperationException("Chamada ainda não foi encerrada.");

        var answered = call.Outcome == CallOutcome.Answered;
        var messageId = Guid.NewGuid();
        var envelope = new Envelope(
            messageId, call.CorrelationId, "call.completed", 1,
            OccurredAt: Ts(call.EndedAt.Value),
            new CallCompletedPayload(
                call.CallId, call.Caller, call.Callee,
                Ts(call.StartedAt),
                answered && call.AnsweredAt is { } a ? Ts(a) : null,
                Ts(call.EndedAt.Value),
                DurationSeconds(call),
                call.Outcome));
        return (messageId, JsonSerializer.Serialize(envelope, Json));
    }
}
