using System.Net;

namespace AudioRelay;

/// <summary>Áudio de uma chamada: RTP (porta par) e RTCP (porta seguinte) de cada perna.</summary>
public sealed class Relay : IDisposable
{
    public string CallId { get; }
    public int PortA { get; }
    public int PortB { get; }

    public UdpBridge Rtp { get; }
    public UdpBridge Rtcp { get; }

    /// <param name="portA">Perna A (chamador): RTP aqui, RTCP na seguinte.</param>
    /// <param name="portB">Perna B (destino): RTP aqui, RTCP na seguinte.</param>
    public Relay(string callId, IPAddress bind, int portA, int portB, TimeSpan relatch, Action<string> log)
    {
        CallId = callId;
        PortA = portA;
        PortB = portB;
        void Log(string msg) => log($"[{callId}] {msg}");
        Rtp = new UdpBridge("rtp", new IPEndPoint(bind, portA), new IPEndPoint(bind, portB), relatch, Log);
        try { Rtcp = new UdpBridge("rtcp", new IPEndPoint(bind, portA + 1), new IPEndPoint(bind, portB + 1), relatch, Log); }
        catch { Rtp.Dispose(); throw; }
    }

    public Task RunAsync(CancellationToken ct) => Task.WhenAll(Rtp.RunAsync(ct), Rtcp.RunAsync(ct));

    /// <summary>Tempo desde o último pacote (RTP ou RTCP: em espera o RTP para, mas o RTCP continua).</summary>
    public TimeSpan IdleFor =>
        TimeSpan.FromMilliseconds(Environment.TickCount64 - Math.Max(Rtp.LastActivityMs, Rtcp.LastActivityMs));

    public object Stats() => new
    {
        callId = CallId,
        portA = PortA,
        portB = PortB,
        idleSeconds = Math.Round(IdleFor.TotalSeconds, 1),
        rtp = new { a = Rtp.A.Snapshot(), b = Rtp.B.Snapshot() },
        rtcp = new { a = Rtcp.A.Snapshot(), b = Rtcp.B.Snapshot() },
    };

    public void Dispose()
    {
        Rtp.Dispose();
        Rtcp.Dispose();
    }
}
