using System.Net;
using System.Net.Sockets;

namespace AudioRelay;

public sealed class UdpBridge : IDisposable
{
    public sealed class Leg
    {
        internal Leg(string name, UdpClient socket) { Name = name; Socket = socket; }

        public string Name { get; }
        internal UdpClient Socket { get; }
        internal readonly object Gate = new();
        internal long LastSeenMs;

        public IPEndPoint? Peer { get; internal set; }
        public long PacketsIn;
        public long BytesIn;
        public long PacketsOut;
        public long Dropped;

        public int LocalPort => ((IPEndPoint)Socket.Client.LocalEndPoint!).Port;

        public object Snapshot()
        {
            lock (Gate)
                return new
                {
                    port = LocalPort,
                    peer = Peer?.ToString(),
                    packetsIn = PacketsIn,
                    bytesIn = BytesIn,
                    packetsOut = Interlocked.Read(ref PacketsOut),
                    dropped = Dropped,
                };
        }
    }

    private readonly long _relatchMs;
    private readonly Action<string> _log;
    private long _lastActivityMs;

    public string Name { get; }
    public Leg A { get; }
    public Leg B { get; }

    public long LastActivityMs => Interlocked.Read(ref _lastActivityMs);

    public UdpBridge(string name, IPEndPoint bindA, IPEndPoint bindB, TimeSpan relatch, Action<string> log)
    {
        Name = name;
        _relatchMs = (long)relatch.TotalMilliseconds;
        _log = log;
        _lastActivityMs = Environment.TickCount64;
        A = new Leg("A", Open(bindA));
        try { B = new Leg("B", Open(bindB)); }
        catch { A.Socket.Dispose(); throw; }
    }

    private static UdpClient Open(IPEndPoint ep)
    {
        var udp = new UdpClient(ep);
        try { udp.Client.IOControl((IOControlCode)(-1744830452), [0], null); } catch { /* só Windows: ignora ICMP unreachable */ }
        return udp;
    }

    public Task RunAsync(CancellationToken ct) => Task.WhenAll(PumpAsync(A, B, ct), PumpAsync(B, A, ct));

    private async Task PumpAsync(Leg from, Leg to, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            UdpReceiveResult r;
            try { r = await from.Socket.ReceiveAsync(ct); }
            catch (OperationCanceledException) { return; }
            catch (ObjectDisposedException) { return; }
            catch (SocketException) { continue; }

            var now = Environment.TickCount64;
            lock (from.Gate)
            {
                if (from.Peer is null || (!from.Peer.Equals(r.RemoteEndPoint) && from.Peer.Address.Equals(r.RemoteEndPoint.Address)
                                          && now - from.LastSeenMs > _relatchMs))
                {
                    var before = from.Peer;
                    from.Peer = r.RemoteEndPoint;
                    _log(before is null
                        ? $"{Name}: perna {from.Name} travada em {r.RemoteEndPoint}"
                        : $"{Name}: perna {from.Name} trocou de {before} para {r.RemoteEndPoint}");
                }
                else if (!from.Peer.Equals(r.RemoteEndPoint))
                {
                    from.Dropped++;
                    continue;
                }
                from.LastSeenMs = now;
                from.PacketsIn++;
                from.BytesIn += r.Buffer.Length;
            }
            Interlocked.Exchange(ref _lastActivityMs, now);

            IPEndPoint? target;
            lock (to.Gate) target = to.Peer;
            if (target is null) continue;

            try
            {
                await to.Socket.SendAsync(r.Buffer, target, ct);
                Interlocked.Increment(ref to.PacketsOut);
            }
            catch (OperationCanceledException) { return; }
            catch (ObjectDisposedException) { return; }
            catch (SocketException) { /* destino sumiu; o próximo pacote tenta de novo */ }
        }
    }

    public void Dispose()
    {
        A.Socket.Dispose();
        B.Socket.Dispose();
    }
}
