using Central.Api.Sip;
using Xunit;

namespace Central.Tests;

public class SdpRewriterTests
{
    private const string MicroSipOffer =
        "v=0\r\n" +
        "o=- 3912345 3912345 IN IP4 192.168.0.21\r\n" +
        "s=pjmedia\r\n" +
        "c=IN IP4 192.168.0.21\r\n" +
        "t=0 0\r\n" +
        "m=audio 4002 RTP/AVP 8 0 101\r\n" +
        "c=IN IP4 192.168.0.21\r\n" +
        "a=rtcp:4003 IN IP4 192.168.0.21\r\n" +
        "a=ice-ufrag:abc\r\n" +
        "a=candidate:1 1 UDP 2130706431 192.168.0.21 4002 typ host\r\n" +
        "a=rtpmap:8 PCMA/8000\r\n" +
        "a=sendrecv\r\n" +
        "m=video 4004 RTP/AVP 96\r\n" +
        "a=rtpmap:96 H264/90000\r\n";

    [Fact]
    public void Points_address_and_audio_port_to_the_relay()
    {
        var sdp = SdpRewriter.PointTo(MicroSipOffer, "10.20.1.7", 40002);

        Assert.DoesNotContain("c=IN IP4 192.168.0.21", sdp);
        Assert.Equal(2, sdp.Split("\r\n").Count(l => l == "c=IN IP4 10.20.1.7")); // nível de sessão e de mídia
        Assert.Contains("m=audio 40002 RTP/AVP 8 0 101\r\n", sdp);
        Assert.Contains("o=- 3912345 3912345 IN IP4 192.168.0.21\r\n", sdp); // origem não muda
        Assert.Contains("a=rtpmap:8 PCMA/8000\r\n", sdp);
        Assert.Contains("a=sendrecv\r\n", sdp);
        Assert.EndsWith("\r\n", sdp);
    }

    [Fact]
    public void Removes_direct_paths_and_disables_other_media()
    {
        var sdp = SdpRewriter.PointTo(MicroSipOffer, "10.20.1.7", 40002);

        Assert.DoesNotContain("a=candidate", sdp);
        Assert.DoesNotContain("a=ice-", sdp);
        Assert.DoesNotContain("a=rtcp:", sdp); // RTCP vai na porta seguinte (40003), que o relay também repassa
        Assert.Contains("m=video 0 RTP/AVP 96\r\n", sdp);
    }

    [Fact]
    public void Keeps_old_style_hold_and_disabled_streams()
    {
        const string hold = "v=0\r\nc=IN IP4 0.0.0.0\r\nm=audio 4002 RTP/AVP 0\r\n";
        Assert.Equal("v=0\r\nc=IN IP4 0.0.0.0\r\nm=audio 40000 RTP/AVP 0\r\n", SdpRewriter.PointTo(hold, "10.0.0.1", 40000));

        const string rejected = "v=0\nc=IN IP4 1.2.3.4\nm=audio 0 RTP/AVP 0\n";
        Assert.Equal("v=0\nc=IN IP4 10.0.0.1\nm=audio 0 RTP/AVP 0\n", SdpRewriter.PointTo(rejected, "10.0.0.1", 40000));
    }
}
