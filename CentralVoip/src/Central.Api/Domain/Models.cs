namespace Central.Api.Domain;

public static class CallStatus
{
    public const string Requested = "requested";
    public const string Connecting = "connecting";
    public const string Ringing = "ringing";
    public const string InCall = "in_call";
    public const string Completed = "completed";
    public const string Failed = "failed";
}

public static class CallOutcome
{
    public const string Answered = "answered";
    public const string Missed = "missed";
    public const string Rejected = "rejected";
}

public sealed class CallRow
{
    public string CallId { get; set; } = "";
    public string Caller { get; set; } = "";
    public string Callee { get; set; } = "";
    public string Status { get; set; } = CallStatus.Requested;
    public string? Outcome { get; set; }
    public string? FailureReason { get; set; }
    public string? MediaSessionId { get; set; }
    public Guid CorrelationId { get; set; }
    public DateTime StartedAt { get; set; }
    public DateTime? AnsweredAt { get; set; }
    public DateTime? EndedAt { get; set; }
    public DateTime? RingDeadline { get; set; }
    public DateTime UpdatedAt { get; set; }

    public bool Audio { get; set; }
    public string? AudioNode { get; set; }
    public string? AudioNodeUrl { get; set; }
    public string? AudioHost { get; set; }
    public int? AudioPortA { get; set; }
    public int? AudioPortB { get; set; }
}
