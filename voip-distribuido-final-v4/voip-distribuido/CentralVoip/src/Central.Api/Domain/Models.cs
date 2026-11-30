namespace Central.Api.Domain;

public static class CallStatus
{
    public const string Requested = "requested";   // aceito (202), aguardando processamento
    public const string Connecting = "connecting"; // ramais reservados, abrindo sessão de mídia
    public const string Ringing = "ringing";       // chamando o destino
    public const string InCall = "in_call";        // atendida
    public const string Completed = "completed";   // encerrada (ver Outcome)
    public const string Failed = "failed";         // não completou; passos desfeitos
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

    // Áudio pelo nó de mídia (sessão da chamada no media-1/media-2)
    public bool Audio { get; set; }              // a chamada quer áudio (chamadas SIP; na API HTTP é opcional)
    public string? AudioNode { get; set; }       // nó escolhido (o de mais portas livres no Scan)
    public string? AudioNodeUrl { get; set; }    // API de controle do nó: gravada assim que a sessão abre (para compensar)
    public string? AudioHost { get; set; }
    public int? AudioPortA { get; set; }
    public int? AudioPortB { get; set; }
}
