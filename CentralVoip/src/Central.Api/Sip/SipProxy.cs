using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Text.RegularExpressions;
using Central.Api.Config;
using Central.Api.Media;

namespace Central.Api.Sip;

/// <summary>O que o proxy SIP precisa do domínio da Central (implementado sobre o CallService).</summary>
public interface ISipCalls
{
    Task RegisterAsync(string number, CancellationToken ct);
    Task<string> CreateCallAsync(string caller, string callee, CancellationToken ct);
    Task<(string Status, string? FailureReason)?> GetStatusAsync(string callId, CancellationToken ct);
    Task AnsweredAsync(string callId, CancellationToken ct);
    Task RejectedAsync(string callId, CancellationToken ct);
    Task HangupAsync(string callId, CancellationToken ct);
    /// <summary>Preparação abortada antes de o destino tocar (CANCEL ou prazo): falha a chamada e desfaz as reservas.</summary>
    Task AbortAsync(string callId, string reason, CancellationToken ct);

    /// <summary>Sessão de áudio da chamada no nó de mídia; null = sem relay (o áudio vai direto entre os ramais).</summary>
    Task<AudioEndpoint?> GetAudioAsync(string callId, CancellationToken ct) => Task.FromResult<AudioEndpoint?>(null);
}

/// <summary>
/// Registrar + proxy SIP com estado (UDP). Os clientes (MicroSIP) falam SIP de verdade com a Central:
/// REGISTER, INVITE, 180/200, ACK, BYE, CANCEL. O áudio (RTP) NÃO passa por aqui. Sem nó de mídia o SDP é
/// repassado intacto e os ramais trocam mídia diretamente; com a sessão da chamada num nó de mídia (media-1,
/// media-2), o SDP é reescrito para os dois lados mandarem o áudio para ela (chamador → perna A, destino → perna B).
/// O INVITE só é encaminhado ao destino depois que o fluxo distribuído (reserva dos ramais, etc.) leva a
/// chamada ao estado 'ringing'; se falhar, o chamador recebe um erro SIP (486/404/503).
/// </summary>
public sealed class SipProxy(CentralOptions opt, ISipCalls calls, ILogger<SipProxy> log) : IDisposable
{
    private sealed record Reg(IPEndPoint Ep, DateTime Expires);

    private enum DState { Setup, Ringing, Answered, Ended }

    private sealed class Dialog
    {
        public string SipCallId = "";
        public string Caller = "", Callee = "";
        public IPEndPoint CallerEp = null!, CalleeEp = null!;
        public SipMessage OriginalInvite = null!;
        public SipMessage? ForwardedInvite;
        public string? DbCallId;
        public AudioEndpoint? Audio;
        public DState State = DState.Setup;
        public bool Cancelled;
        public Task Persisting = Task.CompletedTask; // fila das gravações no banco (ver PersistInBackground)
        public DateTime Created = DateTime.UtcNow;
    }

    private sealed class Fwd
    {
        public IPEndPoint Origin = null!;
        public IPEndPoint Target = null!;
        public string SipCallId = "";
        public SipMessage Request = null!;
        public string? OriginKey;          // transação de quem originou o pedido (para repetir a resposta)
        public bool Suppress;
        public DateTime Created = DateTime.UtcNow;
    }

    /// <summary>Transação servidor (RFC 3261, 17.2): guarda a última resposta para repetir em retransmissões.</summary>
    private sealed class ServerTxn
    {
        public DateTime Created = DateTime.UtcNow;
        public volatile SipMessage? LastResponse;
    }

    private readonly ConcurrentDictionary<string, Reg> _regs = new();
    private readonly ConcurrentDictionary<string, Dialog> _dialogs = new();
    private readonly ConcurrentDictionary<string, Fwd> _fwds = new();
    private readonly ConcurrentDictionary<string, ServerTxn> _txns = new();

    private UdpClient? _udp;
    private CancellationTokenSource _cts = new();
    private string _pubHost = "127.0.0.1";
    private int _pubPort;

    public int LocalPort => ((IPEndPoint)_udp!.Client.LocalEndPoint!).Port;

    public void Start(IPAddress bind, int port)
    {
        _udp = new UdpClient(new IPEndPoint(bind, port));
        try { _udp.Client.IOControl((IOControlCode)(-1744830452), [0], null); } catch { /* só Windows: ignora ICMP unreachable */ }
        _pubHost = opt.SipPublicHost;
        _pubPort = opt.SipPublicPort > 0 ? opt.SipPublicPort : LocalPort;
        _ = Task.Run(ReceiveLoopAsync);
        _ = Task.Run(CleanupLoopAsync);
        log.LogInformation("Proxy SIP escutando em UDP {Bind}:{Port} (anunciado como {Host}:{Pub})", bind, LocalPort, _pubHost, _pubPort);
    }

    public void Dispose()
    {
        _cts.Cancel();
        _udp?.Dispose();
    }

    // ============ recepção ============

    private async Task ReceiveLoopAsync()
    {
        while (!_cts.IsCancellationRequested)
        {
            UdpReceiveResult r;
            try { r = await _udp!.ReceiveAsync(_cts.Token); }
            catch (OperationCanceledException) { break; }
            catch (ObjectDisposedException) { break; }
            catch (SocketException) { continue; }
            _ = Task.Run(() => HandleSafeAsync(r.Buffer, r.RemoteEndPoint));
        }
    }

    private async Task HandleSafeAsync(byte[] data, IPEndPoint from)
    {
        try
        {
            var msg = SipMessage.TryParse(data);
            if (msg is null) return;
            if (msg.IsRequest) await OnRequestAsync(msg, from);
            else await OnResponseAsync(msg, from);
        }
        catch (Exception ex) { log.LogError(ex, "Erro tratando mensagem SIP de {From}", from); }
    }

    private async Task OnRequestAsync(SipMessage msg, IPEndPoint from)
    {
        if (msg.Method != "ACK")
        {
            var txn = new ServerTxn();
            var existing = _txns.GetOrAdd(TxnKey(msg), txn);
            if (!ReferenceEquals(existing, txn))
            {
                // Retransmissão UDP (a nossa resposta se perdeu ou ainda não chegou): repete a última resposta
                // da transação, sem repetir o efeito. Sem resposta ainda, a que vier vai responder.
                if (existing.LastResponse is { } last) await SendAsync(last, from);
                return;
            }
        }

        switch (msg.Method)
        {
            case "REGISTER": await OnRegisterAsync(msg, from); break;
            case "OPTIONS": await ReplyAsync(msg, from, 200, "OK"); break;
            case "INVITE" when msg.ToTag is null: await OnInviteAsync(msg, from); break;
            case "CANCEL": await OnCancelAsync(msg, from); break;
            case "ACK": await OnInDialogAsync(msg, from, isAck: true); break;
            default: await OnInDialogAsync(msg, from, isAck: false); break; // BYE, re-INVITE, INFO, UPDATE...
        }
    }

    // ============ REGISTER ============

    private async Task OnRegisterAsync(SipMessage msg, IPEndPoint from)
    {
        var user = SipMessage.UserOf(msg.Get("To"));
        if (user is null) { await ReplyAsync(msg, from, 400, "Bad Request"); return; }

        var contact = msg.Get("Contact");
        var expires = ParseExpires(msg, contact);
        if (contact is not null)
        {
            if (expires == 0) _regs.TryRemove(user, out _);
            else
            {
                _regs[user] = new Reg(from, DateTime.UtcNow.AddSeconds(expires));
                await calls.RegisterAsync(user, _cts.Token);
                log.LogInformation("REGISTER {User} em {Ep} por {Expires}s", user, from, expires);
            }
        }

        var ok = SipMessage.CreateResponse(msg, 200, "OK", Guid.NewGuid().ToString("N")[..8], from);
        if (contact is not null && contact.Trim() != "*")
            ok.Headers.Add(new("Contact", Regex.Replace(contact, @";\s*expires=\d+", "", RegexOptions.IgnoreCase) + $";expires={expires}"));
        ok.Headers.Add(new("Expires", expires.ToString()));
        Remember(TxnKey(msg), ok);
        await SendAsync(ok, from);
    }

    /// <summary>
    /// Validade pedida pelo ramal, limitada a 5 min (a resposta devolve o valor aplicado): os registros ficam em
    /// memória, então depois de um restart da central-sip todo ramal volta em até 5 min.
    /// </summary>
    private static int ParseExpires(SipMessage msg, string? contact)
    {
        var m = contact is null ? Match.Empty : Regex.Match(contact, @";\s*expires=(\d+)", RegexOptions.IgnoreCase);
        var asked = m.Success && int.TryParse(m.Groups[1].Value, out var c) ? c
            : int.TryParse(msg.Get("Expires"), out var e) ? e : 3600;
        return Math.Clamp(asked, 0, 300);
    }

    private bool TryGetReg(string user, out Reg reg) =>
        _regs.TryGetValue(user, out reg!) && reg.Expires > DateTime.UtcNow;

    // ============ INVITE ============

    private async Task OnInviteAsync(SipMessage msg, IPEndPoint from)
    {
        var caller = SipMessage.UserOf(msg.Get("From"));
        var callee = SipMessage.UserOf(msg.RequestUri) ?? SipMessage.UserOf(msg.Get("To"));
        if (caller is null || callee is null || caller == callee) { await ReplyAsync(msg, from, 400, "Bad Request"); return; }

        await ReplyAsync(msg, from, 100, "Trying");
        if (!TryGetReg(caller, out var callerReg)) { await ReplyAsync(msg, from, 403, "Forbidden"); return; }
        if (!callerReg.Ep.Address.Equals(from.Address))
        {
            // Quem liga como 1001 precisa estar no endereço onde o 1001 se registrou
            log.LogWarning("INVITE como {Caller} recusado: veio de {From}, mas o registro é de {Reg}", caller, from, callerReg.Ep);
            await ReplyAsync(msg, from, 403, "Forbidden");
            return;
        }
        if (!TryGetReg(callee, out var calleeReg)) { await ReplyAsync(msg, from, 404, "Not Found"); return; }

        var dialog = new Dialog
        {
            SipCallId = msg.CallId, Caller = caller, Callee = callee,
            CallerEp = from, CalleeEp = calleeReg.Ep, OriginalInvite = msg,
        };
        if (!_dialogs.TryAdd(msg.CallId, dialog)) { await ReplyAsync(msg, from, 482, "Loop Detected"); return; }

        try { await SetupAsync(dialog); }
        catch (Exception ex)
        {
            log.LogError(ex, "Falha ao preparar chamada {CallId}", msg.CallId);
            Finish(dialog);
            await ReplyAsync(msg, from, 503, "Service Unavailable");
        }
    }

    /// <summary>Dispara o fluxo distribuído e espera a chamada chegar a 'ringing' (ou falhar).</summary>
    private async Task SetupAsync(Dialog d)
    {
        var id = d.DbCallId = await calls.CreateCallAsync(d.Caller, d.Callee, _cts.Token);
        var deadline = DateTime.UtcNow.AddMilliseconds(opt.SipSetupTimeoutMs);
        var ringing = false;
        string? failure = null;

        while (DateTime.UtcNow < deadline)
        {
            lock (d) if (d.Cancelled) break; // o chamador desistiu: não espera o fluxo terminar
            var st = await calls.GetStatusAsync(id, _cts.Token);
            if (st is null) break;
            if (st.Value.Status == "ringing") { ringing = true; break; }
            if (st.Value.Status is "failed") { failure = st.Value.FailureReason ?? "unknown"; break; }
            if (st.Value.Status is "completed" or "in_call") break;
            await Task.Delay(100, _cts.Token);
        }

        bool cancelled;
        lock (d) cancelled = d.Cancelled;
        if (cancelled)
        {
            // O chamador desistiu enquanto preparávamos: tocando no banco → não atendida; antes disso → falha.
            if (ringing) await calls.HangupAsync(id, _cts.Token);
            else await calls.AbortAsync(id, "caller_cancelled", _cts.Token);
            Finish(d);
            return;
        }
        if (failure is not null)
        {
            Finish(d);
            var (code, reason) = MapFailure(failure);
            log.LogInformation("Chamada {Id} recusada ({Failure}) -> SIP {Code}", id, failure, code);
            await ReplyAsync(d.OriginalInvite, d.CallerEp, code, reason, toTag: NewTag());
            return;
        }
        if (!ringing)
        {
            Finish(d);
            await calls.AbortAsync(id, "setup_timeout", _cts.Token);
            await ReplyAsync(d.OriginalInvite, d.CallerEp, 503, "Service Unavailable", toTag: NewTag());
            return;
        }

        // O worker já alocou a sessão no nó de mídia; o SDP passa a apontar para ela.
        d.Audio = await calls.GetAudioAsync(id, _cts.Token);
        if (d.Audio is { } a)
            log.LogInformation("Chamada {Id}: áudio pelo {Node} em {Host} (chamador -> {PortA}, destino -> {PortB})",
                id, a.Node, a.Host, a.PortA, a.PortB);

        // Fluxo aprovado: agora sim o destino toca.
        var branch = NewBranch();
        var fwd = d.OriginalInvite.Clone();
        fwd.RequestUri = $"sip:{d.Callee}@{d.CalleeEp}";
        PrepareForward(fwd, branch, recordRoute: true);
        RewriteMedia(fwd, d, d.CalleeEp);
        lock (d)
        {
            cancelled = d.Cancelled;
            if (!cancelled) { d.State = DState.Ringing; d.ForwardedInvite = fwd; }
        }
        if (cancelled)
        {
            await calls.HangupAsync(id, _cts.Token); // já tocava no banco: não atendida
            Finish(d);
            return;
        }
        _fwds[branch] = new Fwd
        {
            Origin = d.CallerEp, Target = d.CalleeEp, SipCallId = d.SipCallId, Request = fwd, OriginKey = TxnKey(d.OriginalInvite),
        };
        await SendAsync(fwd, d.CalleeEp);
        _ = RingTimeoutAsync(d, branch);
    }

    private static (int, string) MapFailure(string reason) => reason switch
    {
        "callee_busy" or "caller_busy" or "extension_busy" => (486, "Busy Here"),
        "callee_not_registered" or "extension_not_found" => (404, "Not Found"),
        "caller_not_registered" or "extension_blocked" => (403, "Forbidden"),
        _ => (503, "Service Unavailable"),
    };

    private async Task RingTimeoutAsync(Dialog d, string branch)
    {
        try { await Task.Delay(TimeSpan.FromSeconds(opt.RingTimeoutSeconds), _cts.Token); }
        catch (OperationCanceledException) { return; }

        lock (d)
        {
            if (d.State != DState.Ringing) return;
            d.State = DState.Ended;
        }
        if (_fwds.TryGetValue(branch, out var f)) f.Suppress = true; // o 487 do destino não precisa chegar ao chamador
        log.LogInformation("Chamada {Id} não atendida (timeout)", d.DbCallId);
        await SendCancelAsync(d);
        await ReplyAsync(d.OriginalInvite, d.CallerEp, 408, "Request Timeout", toTag: NewTag());
        PersistInBackground(d, "não atendida", id =>calls.HangupAsync(id, CancellationToken.None));
        Finish(d);
    }

    // ============ CANCEL ============

    private async Task OnCancelAsync(SipMessage msg, IPEndPoint from)
    {
        if (!_dialogs.TryGetValue(msg.CallId, out var d)) { await ReplyAsync(msg, from, 481, "Call/Transaction Does Not Exist"); return; }
        if (!from.Equals(d.CallerEp))
        {
            log.LogWarning("CANCEL da chamada {CallId} recusado: {From} não é o chamador", msg.CallId, from);
            await ReplyAsync(msg, from, 403, "Forbidden");
            return;
        }
        await ReplyAsync(msg, from, 200, "OK");

        DState state;
        lock (d)
        {
            state = d.State;
            if (state == DState.Setup) d.Cancelled = true;
        }
        switch (state)
        {
            case DState.Setup: // INVITE ainda não encaminhado: encerra a transação do INVITE aqui
                await ReplyAsync(d.OriginalInvite, d.CallerEp, 487, "Request Terminated", toTag: NewTag());
                break;
            case DState.Ringing: // o destino responde 487, que é repassado ao chamador (ver OnInviteResponseAsync)
                await SendCancelAsync(d);
                break;
        }
    }

    private async Task SendCancelAsync(Dialog d)
    {
        var inv = d.ForwardedInvite;
        if (inv is null) return;
        var cancel = new SipMessage { IsRequest = true, Method = "CANCEL", RequestUri = inv.RequestUri };
        cancel.Headers.Add(new("Via", inv.TopVia!)); // mesmo branch do INVITE encaminhado
        foreach (var n in new[] { "From", "To", "Call-ID" }) cancel.Headers.Add(new(n, inv.Get(n)!));
        cancel.Headers.Add(new("CSeq", $"{inv.CSeq.Number} CANCEL"));
        cancel.Headers.Add(new("Max-Forwards", "70"));
        await SendAsync(cancel, d.CalleeEp);
    }

    // ============ ACK / BYE / outros dentro do diálogo ============

    private async Task OnInDialogAsync(SipMessage msg, IPEndPoint from, bool isAck)
    {
        if (!_dialogs.TryGetValue(msg.CallId, out var d))
        {
            if (!isAck) await ReplyAsync(msg, from, 481, "Call/Transaction Does Not Exist");
            return;
        }

        DState state;
        lock (d) state = d.State;
        if (isAck && state != DState.Answered) return; // ACK de resposta de erro: termina aqui

        // Só os dois lados do diálogo mexem nele: um terceiro que conhece o Call-ID não derruba a chamada (BYE)
        // nem injeta re-INVITE/UPDATE.
        var fromCaller = from.Equals(d.CallerEp);
        var fromCallee = from.Equals(d.CalleeEp);
        if (!fromCaller && !fromCallee)
        {
            log.LogWarning("{Method} da chamada {CallId} recusado: {From} não é participante do diálogo", msg.Method, msg.CallId, from);
            if (!isAck) await ReplyAsync(msg, from, 403, "Forbidden");
            return;
        }

        var (targetEp, targetUser) = fromCallee ? (d.CallerEp, d.Caller) : (d.CalleeEp, d.Callee);
        var branch = NewBranch();
        var fwd = msg.Clone();
        fwd.RequestUri = $"sip:{targetUser}@{targetEp}";
        PrepareForward(fwd, branch, recordRoute: false);
        RewriteMedia(fwd, d, targetEp); // re-INVITE (espera/retomada), UPDATE, ACK com SDP
        if (!isAck)
            _fwds[branch] = new Fwd { Origin = from, Target = targetEp, SipCallId = d.SipCallId, Request = fwd, OriginKey = TxnKey(msg) };
        await SendAsync(fwd, targetEp);

        if (msg.Method == "BYE")
        {
            bool first;
            lock (d) { first = d.State != DState.Ended; d.State = DState.Ended; }
            Finish(d);
            if (first) PersistInBackground(d, "BYE", id =>calls.HangupAsync(id, CancellationToken.None));
        }
    }

    // ============ respostas vindas dos ramais ============

    private async Task OnResponseAsync(SipMessage resp, IPEndPoint from)
    {
        var branch = SipMessage.BranchOf(resp.TopVia);
        if (branch is null || !_fwds.TryGetValue(branch, out var fwd)) return;
        if (!from.Equals(fwd.Target)) return; // só quem recebeu o pedido responde (um 486/200 forjado não encerra a chamada)

        resp.PopTopVia(); // remove o nosso Via
        if (_dialogs.TryGetValue(fwd.SipCallId, out var dialog)) RewriteMedia(resp, dialog, fwd.Origin);
        var (_, method) = resp.CSeq;
        if (method == "CANCEL") return;
        if (method == "INVITE") { await OnInviteResponseAsync(resp, fwd); return; }
        await RelayAsync(resp, fwd);
    }

    private async Task OnInviteResponseAsync(SipMessage resp, Fwd fwd)
    {
        _dialogs.TryGetValue(fwd.SipCallId, out var d);
        var code = resp.StatusCode;
        if (code == 100) return;

        if (code < 200)
        {
            if (!fwd.Suppress) await RelayAsync(resp, fwd);
            return;
        }

        if (code < 300) // 200 OK: chamada atendida
        {
            var first = false;
            if (d is not null) lock (d) { if (d.State == DState.Ringing) { d.State = DState.Answered; first = true; } }
            if (!fwd.Suppress) await RelayAsync(resp, fwd);
            if (first) PersistInBackground(d!, "atendida", id =>calls.AnsweredAsync(id, CancellationToken.None));
            return;
        }

        // Resposta final de erro: ACK ao destino (salto a salto) e repasse ao chamador.
        if (d is not null) await SendAckForErrorAsync(fwd, resp);
        if (!fwd.Suppress) await RelayAsync(resp, fwd);
        if (d is null) return;

        bool firstFinal;
        lock (d) { firstFinal = d.State is DState.Ringing; d.State = DState.Ended; }
        Finish(d);
        if (firstFinal)
        {
            if (code == 487) PersistInBackground(d, "cancelada", id => calls.HangupAsync(id, CancellationToken.None)); // → missed
            else PersistInBackground(d, "recusada", id => calls.RejectedAsync(id, CancellationToken.None));
        }
    }

    private async Task SendAckForErrorAsync(Fwd fwd, SipMessage resp)
    {
        var inv = fwd.Request;
        var ack = new SipMessage { IsRequest = true, Method = "ACK", RequestUri = inv.RequestUri };
        ack.Headers.Add(new("Via", inv.TopVia!));
        ack.Headers.Add(new("From", inv.Get("From")!));
        ack.Headers.Add(new("To", resp.Get("To") ?? inv.Get("To")!));
        ack.Headers.Add(new("Call-ID", inv.CallId));
        ack.Headers.Add(new("CSeq", $"{inv.CSeq.Number} ACK"));
        ack.Headers.Add(new("Max-Forwards", "70"));
        await SendAsync(ack, fwd.Target);
    }

    // ============ utilitários ============

    private void PrepareForward(SipMessage m, string branch, bool recordRoute)
    {
        var mf = int.TryParse(m.Get("Max-Forwards"), out var v) ? v : 70;
        m.Set("Max-Forwards", Math.Max(mf - 1, 0).ToString());
        var self = $"{_pubHost}:{_pubPort}";
        foreach (var r in m.GetAll("Route").ToList())
            if (r.Contains(self, StringComparison.Ordinal)) { m.Remove("Route"); break; }
        if (recordRoute) m.AddFirst("Record-Route", $"<sip:{self};lr>");
        m.AddFirst("Via", $"SIP/2.0/UDP {self};branch={branch}");
    }

    /// <summary>
    /// Com nó de mídia, todo SDP que vai para o chamador aponta para a perna A do relay, e todo SDP que vai
    /// para o destino aponta para a perna B. O relay descobre o endereço real de cada ramal pelo primeiro pacote.
    /// </summary>
    private static void RewriteMedia(SipMessage m, Dialog d, IPEndPoint to)
    {
        if (d.Audio is not { } audio || m.Body.Length == 0) return;
        var type = m.Get("Content-Type");
        var isSdp = type is null
            ? m.Body.StartsWith("v=0", StringComparison.Ordinal)
            : type.Contains("application/sdp", StringComparison.OrdinalIgnoreCase);
        if (!isSdp) return;
        m.Body = SdpRewriter.PointTo(m.Body, audio.Host, to.Equals(d.CallerEp) ? audio.PortA : audio.PortB);
    }

    private void Finish(Dialog d) => _dialogs.TryRemove(d.SipCallId, out _);

    private static string NewBranch() => "z9hG4bK" + Guid.NewGuid().ToString("N")[..16];
    private static string NewTag() => Guid.NewGuid().ToString("N")[..8];

    private static string TxnKey(SipMessage req) => $"{req.CallId}|{req.Get("CSeq")}|{SipMessage.BranchOf(req.TopVia)}";

    private void Remember(string? key, SipMessage response)
    {
        if (key is not null && _txns.TryGetValue(key, out var txn)) txn.LastResponse = response;
    }

    private Task ReplyAsync(SipMessage req, IPEndPoint to, int code, string reason, string? toTag = null)
    {
        var resp = SipMessage.CreateResponse(req, code, reason, toTag, to);
        if (req.Method != "ACK") Remember(TxnKey(req), resp);
        return SendAsync(resp, to);
    }

    /// <summary>Repassa a resposta do outro lado para quem originou o pedido, guardando-a para retransmissões.</summary>
    private Task RelayAsync(SipMessage resp, Fwd fwd)
    {
        Remember(fwd.OriginKey, resp);
        return SendAsync(resp, fwd.Origin);
    }

    private async Task SendAsync(SipMessage m, IPEndPoint to)
    {
        try
        {
            var bytes = m.ToBytes();
            await _udp!.SendAsync(bytes, bytes.Length, to);
        }
        catch (Exception ex) when (ex is SocketException or ObjectDisposedException)
        {
            log.LogWarning("Falha ao enviar SIP para {To}: {Error}", to, ex.Message);
        }
    }

    /// <summary>
    /// Leva ao domínio um evento de sinalização que já aconteceu (BYE, 200 OK, CANCEL...). Se o banco estiver fora,
    /// o diálogo SIP já terminou para os ramais, então o comando não pode se perder: tenta de novo com backoff
    /// por até ~10 min (a chamada não fica presa em in_call/busy depois que o banco volta). Os comandos da mesma
    /// chamada rodam em fila, na ordem em que aconteceram: um BYE nunca é gravado antes do 200 OK (senão viraria missed).
    /// </summary>
    private void PersistInBackground(Dialog d, string what, Func<string, Task> action)
    {
        if (d.DbCallId is not { } callId) return;
        lock (d) d.Persisting = d.Persisting.ContinueWith(_ => PersistAsync(callId, what, action), TaskScheduler.Default).Unwrap();
    }

    private async Task PersistAsync(string callId, string what, Func<string, Task> action)
    {
        var started = DateTime.UtcNow;
        for (var attempt = 1; ; attempt++)
        {
            try
            {
                await action(callId);
                if (attempt > 1) log.LogInformation("Chamada {CallId} ({What}) gravada na tentativa {Attempt}", callId, what, attempt);
                return;
            }
            catch (Exception ex) when (!_cts.IsCancellationRequested && DateTime.UtcNow - started < TimeSpan.FromMinutes(10))
            {
                var wait = TimeSpan.FromSeconds(Math.Min(30, Math.Pow(2, Math.Min(attempt, 5))));
                log.LogWarning("Falha ao gravar a chamada {CallId} ({What}): {Error}; nova tentativa em {Wait}s",
                    callId, what, ex.Message, wait.TotalSeconds);
                try { await Task.Delay(wait, _cts.Token); } catch (OperationCanceledException) { return; }
            }
            catch (Exception ex)
            {
                log.LogError(ex, "Desisti de gravar a chamada {CallId} ({What})", callId, what);
                return;
            }
        }
    }

    private async Task CleanupLoopAsync()
    {
        while (!_cts.IsCancellationRequested)
        {
            try { await Task.Delay(TimeSpan.FromSeconds(30), _cts.Token); } catch (OperationCanceledException) { return; }
            var now = DateTime.UtcNow;
            foreach (var kv in _txns.Where(kv => now - kv.Value.Created > TimeSpan.FromMinutes(3))) _txns.TryRemove(kv.Key, out _);
            foreach (var kv in _fwds.Where(kv => now - kv.Value.Created > TimeSpan.FromHours(2))) _fwds.TryRemove(kv.Key, out _);
            foreach (var kv in _regs.Where(kv => kv.Value.Expires < now)) _regs.TryRemove(kv.Key, out _);
            // Mesmo limite do sweep da Central: com 1 h a chamada já foi encerrada no banco (BYE perdido, ramal travou).
            foreach (var kv in _dialogs.Where(kv => now - kv.Value.Created > TimeSpan.FromHours(1)))
                _dialogs.TryRemove(kv.Key, out _);
        }
    }
}
