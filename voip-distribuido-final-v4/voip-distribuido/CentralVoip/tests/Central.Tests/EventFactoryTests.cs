using System.Text.Json.Nodes;
using Central.Api.Domain;
using Central.Api.Messaging;
using Json.Schema;
using Xunit;

namespace Central.Tests;

public class EventFactoryTests
{
    private static readonly JsonSchema Schema = JsonSchema.FromText(File.ReadAllText(FindContract()));

    private static string FindContract()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null && !File.Exists(Path.Combine(dir.FullName, "contracts", "call.completed.v1.schema.json")))
            dir = dir.Parent;
        return Path.Combine(dir!.FullName, "contracts", "call.completed.v1.schema.json");
    }

    private static CallRow Call(string outcome, int talkSeconds)
    {
        var start = new DateTime(2026, 11, 20, 14, 0, 0, DateTimeKind.Utc);
        var answered = start.AddSeconds(5);
        return new CallRow
        {
            CallId = "call-test", Caller = "1001", Callee = "1002", CorrelationId = Guid.NewGuid(),
            Status = CallStatus.Completed, Outcome = outcome, StartedAt = start,
            AnsweredAt = outcome == CallOutcome.Answered ? answered : null,
            EndedAt = outcome == CallOutcome.Answered ? answered.AddSeconds(talkSeconds) : start.AddSeconds(30),
        };
    }

    private static bool IsValid(string body) =>
        Schema.Evaluate(System.Text.Json.JsonDocument.Parse(body).RootElement, new EvaluationOptions { OutputFormat = OutputFormat.List }).IsValid;

    [Theory]
    [InlineData(CallOutcome.Answered, 325)]
    [InlineData(CallOutcome.Missed, 0)]
    [InlineData(CallOutcome.Rejected, 0)]
    public void Event_matches_contract_schema(string outcome, int talk)
    {
        var (_, body) = EventFactory.CallCompleted(Call(outcome, talk));
        Assert.True(IsValid(body), body);
    }

    [Fact]
    public void Missed_call_omits_answeredAt_and_has_zero_duration()
    {
        var (_, body) = EventFactory.CallCompleted(Call(CallOutcome.Missed, 0));
        var payload = JsonNode.Parse(body)!["payload"]!;
        Assert.Null(payload["answeredAt"]);
        Assert.Equal(0, (int)payload["durationSeconds"]!);
    }

    [Fact]
    public void Answered_duration_is_talk_time_rounded_down()
    {
        var call = Call(CallOutcome.Answered, 10);
        call.EndedAt = call.AnsweredAt!.Value.AddSeconds(10.9);
        Assert.Equal(10, EventFactory.DurationSeconds(call));
    }

    [Fact]
    public void Envelope_keeps_correlation_id_and_has_unique_message_id()
    {
        var call = Call(CallOutcome.Answered, 5);
        var (id1, b1) = EventFactory.CallCompleted(call);
        var (id2, _) = EventFactory.CallCompleted(call);
        Assert.NotEqual(id1, id2);
        Assert.Equal(call.CorrelationId.ToString(), (string)JsonNode.Parse(b1)!["correlationId"]!);
    }
}
