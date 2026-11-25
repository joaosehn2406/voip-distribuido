using System.Net;
using System.Net.Sockets;
using System.Text;
using AudioRelay;

namespace AudioRelay.Tests;

/// <summary>"Softphones" falsos em loopback falando com o relay por UDP.</summary>
public sealed class UdpBridgeTests : IDisposable
{
    private readonly CancellationTokenSource _cts = new();
    private readonly UdpBridge _bridge;
    private readonly UdpClient _caller = new(new IPEndPoint(IPAddress.Loopback, 0));
    private readonly UdpClient _callee = new(new IPEndPoint(IPAddress.Loopback, 0));
    private readonly UdpClient _intruder = new(new IPEndPoint(IPAddress.Loopback, 0));
    private readonly IPEndPoint _legA;
    private readonly IPEndPoint _legB;

    public UdpBridgeTests()
    {
        var any = new IPEndPoint(IPAddress.Loopback, 0);
        _bridge = new UdpBridge("rtp", any, any, TimeSpan.FromMilliseconds(300), _ => { });
        _legA = new IPEndPoint(IPAddress.Loopback, _bridge.A.LocalPort);
        _legB = new IPEndPoint(IPAddress.Loopback, _bridge.B.LocalPort);
        _ = _bridge.RunAsync(_cts.Token);
    }

    public void Dispose()
    {
        _cts.Cancel();
        _bridge.Dispose();
        _caller.Dispose();
        _callee.Dispose();
        _intruder.Dispose();
    }

    private static Task SendAsync(UdpClient from, string text, IPEndPoint to) =>
        from.SendAsync(Encoding.ASCII.GetBytes(text), to).AsTask();

    private static async Task<string?> RecvAsync(UdpClient udp, int ms = 1000)
    {
        using var cts = new CancellationTokenSource(ms);
        try { return Encoding.ASCII.GetString((await udp.ReceiveAsync(cts.Token)).Buffer); }
        catch (OperationCanceledException) { return null; }
    }

    private async Task LatchBothAsync()
    {
        await SendAsync(_caller, "hello-a", _legA);
        // Espera a perna A travar antes do B falar: as duas pernas têm loops próprios, e se o B fosse
        // processado primeiro o "hello-a" seria repassado ao destino e atrapalharia as asserções.
        for (var i = 0; i < 100 && _bridge.A.Peer is null; i++) await Task.Delay(10);
        await SendAsync(_callee, "hello-b", _legB);
        Assert.Equal("hello-b", await RecvAsync(_caller)); // B já sabe para onde mandar: A travou primeiro
    }

    [Fact]
    public async Task Forwards_audio_both_ways_after_each_side_speaks()
    {
        await LatchBothAsync();

        await SendAsync(_caller, "rtp-1", _legA);
        Assert.Equal("rtp-1", await RecvAsync(_callee));
        await SendAsync(_callee, "rtp-2", _legB);
        Assert.Equal("rtp-2", await RecvAsync(_caller));

        Assert.Equal(_caller.Client.LocalEndPoint, _bridge.A.Peer);
        Assert.Equal(_callee.Client.LocalEndPoint, _bridge.B.Peer);
    }

    [Fact]
    public async Task First_packet_is_dropped_while_the_other_side_is_unknown()
    {
        await SendAsync(_caller, "cedo-demais", _legA);
        Assert.Null(await RecvAsync(_callee, 300)); // B ainda não falou: o relay não sabe o endereço dele
        Assert.Equal(1, _bridge.A.PacketsIn);
        Assert.Equal(0, Interlocked.Read(ref _bridge.B.PacketsOut));
    }

    [Fact]
    public async Task Third_party_packets_are_dropped_while_the_latched_peer_is_active()
    {
        await LatchBothAsync();

        await SendAsync(_intruder, "intruso", _legA);
        Assert.Null(await RecvAsync(_callee, 300));
        Assert.Equal(1, _bridge.A.Dropped);
    }

    [Fact]
    public async Task Leg_relatches_after_the_peer_goes_silent()
    {
        await LatchBothAsync();
        await Task.Delay(500); // maior que o relatch (300 ms)

        await SendAsync(_intruder, "nova-porta", _legA); // ex.: o softphone trocou de porta num re-INVITE
        Assert.Equal("nova-porta", await RecvAsync(_callee));
        Assert.Equal(_intruder.Client.LocalEndPoint, _bridge.A.Peer);
    }

    [Fact]
    public async Task Activity_clock_moves_with_traffic()
    {
        var before = _bridge.LastActivityMs;
        await Task.Delay(50);
        await SendAsync(_caller, "x", _legA);
        await Task.Delay(100);
        Assert.True(_bridge.LastActivityMs > before);
    }
}
