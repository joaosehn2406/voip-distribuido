using System.Net;
using Central.Api.Config;
using Central.Api.Domain;
using Central.Api.Media;

namespace Central.Api.Sip;

public sealed class SipCallsAdapter(CallService svc) : ISipCalls
{
    public Task RegisterAsync(string number, CancellationToken ct) => svc.RegisterExtensionAsync(number, ct);

    // Chamada SIP = ramais de verdade querendo conversar: pede áudio num nó de mídia (se AUDIO_RELAY_ENABLED)
    public Task<string> CreateCallAsync(string caller, string callee, CancellationToken ct) =>
        svc.RequestCallAsync(caller, callee, audio: true, ct);

    public async Task<AudioEndpoint?> GetAudioAsync(string callId, CancellationToken ct)
    {
        var c = await svc.GetAsync(callId, ct);
        return c is { AudioNode: { } node, AudioNodeUrl: { } url, AudioHost: { } host, AudioPortA: { } a, AudioPortB: { } b }
            ? new AudioEndpoint(node, url, host, a, b)
            : null;
    }

    public async Task<(string Status, string? FailureReason)?> GetStatusAsync(string callId, CancellationToken ct)
    {
        var c = await svc.GetAsync(callId, ct);
        return c is null ? null : (c.Status, c.FailureReason);
    }

    public Task AnsweredAsync(string callId, CancellationToken ct) => svc.AnswerAsync(callId, ct);
    public Task RejectedAsync(string callId, CancellationToken ct) => svc.RejectAsync(callId, ct);
    public Task HangupAsync(string callId, CancellationToken ct) => svc.HangupAsync(callId, ct);
    public Task AbortAsync(string callId, string reason, CancellationToken ct) =>
        svc.FailAsync(callId, reason, [CallStatus.Requested, CallStatus.Connecting, CallStatus.Ringing], ct);
}

public sealed class SipHostedService(CentralOptions options, ISipCalls calls, ILoggerFactory loggers) : IHostedService
{
    private SipProxy? _proxy;

    public Task StartAsync(CancellationToken ct)
    {
        _proxy = new SipProxy(options, calls, loggers.CreateLogger<SipProxy>());
        _proxy.Start(IPAddress.Any, options.SipPort);
        return Task.CompletedTask;
    }

    public Task StopAsync(CancellationToken ct)
    {
        _proxy?.Dispose();
        return Task.CompletedTask;
    }
}
