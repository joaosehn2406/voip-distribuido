using System.Net;
using System.Net.Sockets;
using Central.Api.Config;
using Central.Api.Media;
using Central.Api.Sip;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace Central.Tests;

/// <summary>Testes de ponta a ponta do proxy SIP por UDP em loopback, com "ramais" falsos e o domínio simulado.</summary>
public class SipProxyTests : IDisposable
{
    private sealed class FakeCalls : ISipCalls
    {
        public string Status = "ringing";
        public string? Failure;
        private readonly System.Collections.Concurrent.ConcurrentQueue<string> _log = new();
        public void Add(string s) => _log.Enqueue(s);
        public bool Has(string s) { for (var i = 0; i < 50; i++) { if (_log.Contains(s)) return true; Thread.Sleep(20); } return false; }
        public Task RegisterAsync(string n, CancellationToken ct) { Add($"register:{n}"); return Task.CompletedTask; }
        public Task<string> CreateCallAsync(string a, string b, CancellationToken ct) { Add($"create:{a}>{b}"); return Task.FromResult("call-1"); }
        public Task<(string, string?)?> GetStatusAsync(string id, CancellationToken ct) =>
            Task.FromResult<(string, string?)?>((Status, Failure));
        public Task AnsweredAsync(string id, CancellationToken ct) { Add("answered"); return Task.CompletedTask; }
        public Task RejectedAsync(string id, CancellationToken ct) { Add("rejected"); return Task.CompletedTask; }
        public Task HangupAsync(string id, CancellationToken ct) { Add("hangup"); return Task.CompletedTask; }
        public AudioEndpoint? Audio;
        public Task<AudioEndpoint?> GetAudioAsync(string id, CancellationToken ct) => Task.FromResult(Audio);
    }

    private sealed class Ua(string user, IPAddress? ip = null) : IDisposable
    {
        public readonly string User = user;
        public readonly UdpClient Udp = new(new IPEndPoint(ip ?? IPAddress.Loopback, 0));
        public IPEndPoint Ep => (IPEndPoint)Udp.Client.LocalEndPoint!;
        public void Dispose() => Udp.Dispose();

        public Task SendAsync(string raw, IPEndPoint to) { var b = System.Text.Encoding.UTF8.GetBytes(raw); return Udp.SendAsync(b, b.Length, to); }
        public Task SendAsync(SipMessage m, IPEndPoint to) { var b = m.ToBytes(); return Udp.SendAsync(b, b.Length, to); }

        public async Task<SipMessage> RecvAsync()
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(4));
            var r = await Udp.ReceiveAsync(cts.Token);
            return SipMessage.TryParse(r.Buffer)!;
        }
    }

    private readonly FakeCalls _calls = new();
    private readonly SipProxy _proxy;
    private readonly IPEndPoint _proxyEp;
    private readonly Ua _alice = new("1001");
    private readonly Ua _bob = new("2001");

    public SipProxyTests()
    {
        _proxy = new SipProxy(new CentralOptions { SipPublicHost = "127.0.0.1", RingTimeoutSeconds = 30 }, _calls, NullLogger<SipProxy>.Instance);
        _proxy.Start(IPAddress.Loopback, 0);
        _proxyEp = new IPEndPoint(IPAddress.Loopback, _proxy.LocalPort);
    }

    public void Dispose() { _proxy.Dispose(); _alice.Dispose(); _bob.Dispose(); }

    private async Task RegisterAsync(Ua ua)
    {
        await ua.SendAsync($"REGISTER sip:test SIP/2.0\r\nVia: SIP/2.0/UDP {ua.Ep};branch=z9hG4bKreg{ua.User};rport\r\nFrom: <sip:{ua.User}@test>;tag=r{ua.User}\r\nTo: <sip:{ua.User}@test>\r\nCall-ID: reg-{ua.User}\r\nCSeq: 1 REGISTER\r\nContact: <sip:{ua.User}@{ua.Ep}>\r\nExpires: 300\r\nMax-Forwards: 70\r\nContent-Length: 0\r\n\r\n", _proxyEp);
        var ok = await ua.RecvAsync();
        Assert.Equal(200, ok.StatusCode);
        Assert.Contains("expires=300", ok.Get("Contact"));
    }

    private const string Sdp = "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio 4000 RTP/AVP 0\r\n";

    private async Task SendInviteAsync(string from, string to, Ua ua, string callId = "call-abc")
    {
        await ua.SendAsync($"INVITE sip:{to}@test SIP/2.0\r\nVia: SIP/2.0/UDP {ua.Ep};branch=z9hG4bKinv{callId};rport\r\nFrom: <sip:{from}@test>;tag=ft\r\nTo: <sip:{to}@test>\r\nCall-ID: {callId}\r\nCSeq: 1 INVITE\r\nContact: <sip:{from}@{ua.Ep}>\r\nMax-Forwards: 70\r\nContent-Type: application/sdp\r\nContent-Length: {Sdp.Length}\r\n\r\n{Sdp}", _proxyEp);
    }

    private async Task<SipMessage> EstablishRingingAsync()
    {
        await RegisterAsync(_alice);
        await RegisterAsync(_bob);
        await SendInviteAsync("1001", "2001", _alice);
        Assert.Equal(100, (await _alice.RecvAsync()).StatusCode);
        var inviteAtBob = await _bob.RecvAsync();
        Assert.Equal("INVITE", inviteAtBob.Method);
        return inviteAtBob;
    }

    [Fact]
    public async Task Full_call_register_invite_ring_answer_ack_bye()
    {
        var invite = await EstablishRingingAsync();

        // o destino recebe o INVITE roteado pela Central, com SDP intacto e Record-Route
        Assert.Equal($"sip:2001@{_bob.Ep}", invite.RequestUri);
        Assert.Equal(2, invite.GetAll("Via").Count());
        Assert.Contains($"127.0.0.1:{_proxy.LocalPort}", invite.Get("Record-Route"));
        Assert.Equal(Sdp, invite.Body);
        Assert.True(_calls.Has("create:1001>2001"));

        // 180 Ringing e 200 OK voltam ao chamador (sem o Via da Central)
        await _bob.SendAsync(SipMessage.CreateResponse(invite, 180, "Ringing", "bt"), _proxyEp);
        var ringing = await _alice.RecvAsync();
        Assert.Equal(180, ringing.StatusCode);
        Assert.Single(ringing.GetAll("Via"));

        var ok = SipMessage.CreateResponse(invite, 200, "OK", "bt");
        ok.Headers.Add(new("Contact", $"<sip:2001@{_bob.Ep}>"));
        ok.Body = Sdp;
        await _bob.SendAsync(ok, _proxyEp);
        var okAtAlice = await _alice.RecvAsync();
        Assert.Equal(200, okAtAlice.StatusCode);
        Assert.Equal(Sdp, okAtAlice.Body);
        Assert.True(_calls.Has("answered"));

        // ACK do 200 segue ao destino
        await _alice.SendAsync($"ACK sip:2001@{_bob.Ep} SIP/2.0\r\nVia: SIP/2.0/UDP {_alice.Ep};branch=z9hG4bKack1\r\nRoute: <sip:127.0.0.1:{_proxy.LocalPort};lr>\r\nFrom: <sip:1001@test>;tag=ft\r\nTo: <sip:2001@test>;tag=bt\r\nCall-ID: call-abc\r\nCSeq: 1 ACK\r\nMax-Forwards: 70\r\nContent-Length: 0\r\n\r\n", _proxyEp);
        var ack = await _bob.RecvAsync();
        Assert.Equal("ACK", ack.Method);
        Assert.Null(ack.Get("Route"));

        // BYE do chamador chega ao destino; o 200 volta; a chamada é encerrada no domínio
        await _alice.SendAsync($"BYE sip:2001@{_bob.Ep} SIP/2.0\r\nVia: SIP/2.0/UDP {_alice.Ep};branch=z9hG4bKbye1\r\nFrom: <sip:1001@test>;tag=ft\r\nTo: <sip:2001@test>;tag=bt\r\nCall-ID: call-abc\r\nCSeq: 2 BYE\r\nMax-Forwards: 70\r\nContent-Length: 0\r\n\r\n", _proxyEp);
        var bye = await _bob.RecvAsync();
        Assert.Equal("BYE", bye.Method);
        await _bob.SendAsync(SipMessage.CreateResponse(bye, 200, "OK"), _proxyEp);
        Assert.Equal(200, (await _alice.RecvAsync()).StatusCode);
        Assert.True(_calls.Has("hangup"));
    }

    [Fact]
    public async Task With_media_node_each_side_sends_audio_to_its_relay_leg()
    {
        _calls.Audio = new AudioEndpoint("media-1", "http://10.20.1.7:10000", "10.20.1.7", 10000, 10002);
        var invite = await EstablishRingingAsync();

        // O destino recebe o SDP do chamador apontando para a perna B do relay
        Assert.Contains("c=IN IP4 10.20.1.7\r\n", invite.Body);
        Assert.Contains("m=audio 10002 RTP/AVP 0\r\n", invite.Body);
        Assert.DoesNotContain("c=IN IP4 127.0.0.1", invite.Body);

        // O chamador recebe o SDP do destino apontando para a perna A
        var ok = SipMessage.CreateResponse(invite, 200, "OK", "bt");
        ok.Headers.Add(new("Contact", $"<sip:2001@{_bob.Ep}>"));
        ok.Headers.Add(new("Content-Type", "application/sdp"));
        ok.Body = Sdp;
        await _bob.SendAsync(ok, _proxyEp);
        var okAtAlice = await _alice.RecvAsync();
        Assert.Equal(200, okAtAlice.StatusCode);
        Assert.Contains("c=IN IP4 10.20.1.7\r\n", okAtAlice.Body);
        Assert.Contains("m=audio 10000 RTP/AVP 0\r\n", okAtAlice.Body);

        // re-INVITE do destino (ex.: colocar em espera) chega ao chamador também apontando para a perna A
        await _alice.SendAsync($"ACK sip:2001@{_bob.Ep} SIP/2.0\r\nVia: SIP/2.0/UDP {_alice.Ep};branch=z9hG4bKack2\r\nFrom: <sip:1001@test>;tag=ft\r\nTo: <sip:2001@test>;tag=bt\r\nCall-ID: call-abc\r\nCSeq: 1 ACK\r\nMax-Forwards: 70\r\nContent-Length: 0\r\n\r\n", _proxyEp);
        Assert.Equal("ACK", (await _bob.RecvAsync()).Method);
        await _bob.SendAsync($"INVITE sip:1001@{_alice.Ep} SIP/2.0\r\nVia: SIP/2.0/UDP {_bob.Ep};branch=z9hG4bKreinv1\r\nFrom: <sip:2001@test>;tag=bt\r\nTo: <sip:1001@test>;tag=ft\r\nCall-ID: call-abc\r\nCSeq: 2 INVITE\r\nContact: <sip:2001@{_bob.Ep}>\r\nMax-Forwards: 70\r\nContent-Type: application/sdp\r\nContent-Length: {Sdp.Length}\r\n\r\n{Sdp}", _proxyEp);
        var reInvite = await _alice.RecvAsync();
        Assert.Equal("INVITE", reInvite.Method);
        Assert.Contains("m=audio 10000 RTP/AVP 0\r\n", reInvite.Body);
    }

    [Fact]
    public async Task Invite_to_unregistered_callee_gets_404()
    {
        await RegisterAsync(_alice);
        await SendInviteAsync("1001", "2001", _alice);
        Assert.Equal(100, (await _alice.RecvAsync()).StatusCode);
        Assert.Equal(404, (await _alice.RecvAsync()).StatusCode);
        Assert.False(_calls.Has("create:1001>2001"));
    }

    [Fact]
    public async Task Busy_callee_is_reported_as_486_and_nothing_reaches_the_callee()
    {
        _calls.Status = "failed";
        _calls.Failure = "callee_busy";
        await RegisterAsync(_alice);
        await RegisterAsync(_bob);
        await SendInviteAsync("1001", "2001", _alice);
        Assert.Equal(100, (await _alice.RecvAsync()).StatusCode);
        Assert.Equal(486, (await _alice.RecvAsync()).StatusCode);

        using var cts = new CancellationTokenSource(300);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(async () => await _bob.Udp.ReceiveAsync(cts.Token));
    }

    [Fact]
    public async Task Callee_rejection_is_forwarded_and_acked()
    {
        var invite = await EstablishRingingAsync();
        await _bob.SendAsync(SipMessage.CreateResponse(invite, 486, "Busy Here", "bt"), _proxyEp);

        Assert.Equal(486, (await _alice.RecvAsync()).StatusCode);
        var ack = await _bob.RecvAsync(); // a Central dá ACK ao destino (salto a salto)
        Assert.Equal("ACK", ack.Method);
        await Task.Delay(100);
        Assert.True(_calls.Has("rejected"));
    }

    [Fact]
    public async Task Cancel_while_ringing_reaches_callee_and_marks_missed()
    {
        var invite = await EstablishRingingAsync();
        await _alice.SendAsync($"CANCEL sip:2001@test SIP/2.0\r\nVia: SIP/2.0/UDP {_alice.Ep};branch=z9hG4bKinvcall-abc\r\nFrom: <sip:1001@test>;tag=ft\r\nTo: <sip:2001@test>\r\nCall-ID: call-abc\r\nCSeq: 1 CANCEL\r\nMax-Forwards: 70\r\nContent-Length: 0\r\n\r\n", _proxyEp);
        Assert.Equal(200, (await _alice.RecvAsync()).StatusCode); // 200 ao CANCEL

        var cancel = await _bob.RecvAsync();
        Assert.Equal("CANCEL", cancel.Method);

        await _bob.SendAsync(SipMessage.CreateResponse(invite, 487, "Request Terminated", "bt"), _proxyEp);
        Assert.Equal(487, (await _alice.RecvAsync()).StatusCode);
        await Task.Delay(100);
        Assert.True(_calls.Has("hangup"));
    }

    [Fact]
    public void Parser_handles_compact_headers_and_via_popping()
    {
        var raw = "INVITE sip:2001@h SIP/2.0\r\nv: SIP/2.0/UDP a:1;branch=z9hG4bKx, SIP/2.0/UDP b:2;branch=z9hG4bKy\r\nf: <sip:1001@h>;tag=1\r\nt: <sip:2001@h>\r\ni: abc\r\nCSeq: 7 INVITE\r\nl: 0\r\n\r\n";
        var m = SipMessage.TryParse(System.Text.Encoding.UTF8.GetBytes(raw))!;
        Assert.Equal("abc", m.CallId);
        Assert.Equal((7, "INVITE"), m.CSeq);
        Assert.Equal("z9hG4bKx", SipMessage.BranchOf(m.TopVia));
        m.PopTopVia();
        Assert.Equal("z9hG4bKy", SipMessage.BranchOf(m.TopVia));
        Assert.Equal("1001", SipMessage.UserOf(m.Get("From")));
    }

    private static string Bye(Ua from, string branch) =>
        $"BYE sip:x@test SIP/2.0\r\nVia: SIP/2.0/UDP {from.Ep};branch={branch}\r\nFrom: <sip:1001@test>;tag=ft\r\nTo: <sip:2001@test>;tag=bt\r\nCall-ID: call-abc\r\nCSeq: 2 BYE\r\nMax-Forwards: 70\r\nContent-Length: 0\r\n\r\n";

    [Fact]
    public async Task Bye_from_a_third_party_is_refused_and_does_not_end_the_call()
    {
        var invite = await EstablishRingingAsync();
        var ok = SipMessage.CreateResponse(invite, 200, "OK", "bt");
        ok.Headers.Add(new("Contact", $"<sip:2001@{_bob.Ep}>"));
        await _bob.SendAsync(ok, _proxyEp);
        Assert.Equal(200, (await _alice.RecvAsync()).StatusCode);

        // Alguém que conhece o Call-ID, mas não é nenhum dos dois lados
        using var mallory = new Ua("6666");
        await mallory.SendAsync(Bye(mallory, "z9hG4bKevil"), _proxyEp);
        Assert.Equal(403, (await mallory.RecvAsync()).StatusCode);
        Assert.False(_calls.Has("hangup"));

        // O BYE de verdade (do chamador) continua funcionando
        await _alice.SendAsync(Bye(_alice, "z9hG4bKbye9"), _proxyEp);
        Assert.Equal("BYE", (await _bob.RecvAsync()).Method);
        Assert.True(_calls.Has("hangup"));
    }

    [Fact]
    public async Task Retransmitted_request_gets_the_same_response_again_without_repeating_the_effect()
    {
        await RegisterAsync(_alice);
        // A resposta do REGISTER "se perdeu": o cliente retransmite (mesmo Call-ID, CSeq e branch)
        await _alice.SendAsync($"REGISTER sip:test SIP/2.0\r\nVia: SIP/2.0/UDP {_alice.Ep};branch=z9hG4bKreg1001;rport\r\nFrom: <sip:1001@test>;tag=r1001\r\nTo: <sip:1001@test>\r\nCall-ID: reg-1001\r\nCSeq: 1 REGISTER\r\nContact: <sip:1001@{_alice.Ep}>\r\nExpires: 300\r\nMax-Forwards: 70\r\nContent-Length: 0\r\n\r\n", _proxyEp);
        var again = await _alice.RecvAsync();
        Assert.Equal(200, again.StatusCode);
        Assert.Equal("1 REGISTER", again.Get("CSeq"));
    }

    [Fact]
    public async Task Invite_from_an_address_other_than_the_callers_registration_is_forbidden()
    {
        await RegisterAsync(_alice);
        await RegisterAsync(_bob);
        using var impostor = new Ua("1001", IPAddress.Parse("127.0.0.2"));
        await SendInviteAsync("1001", "2001", impostor);
        Assert.Equal(100, (await impostor.RecvAsync()).StatusCode);
        Assert.Equal(403, (await impostor.RecvAsync()).StatusCode);
        Assert.False(_calls.Has("create:1001>2001"));
    }
}
