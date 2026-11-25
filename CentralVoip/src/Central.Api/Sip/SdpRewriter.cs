namespace Central.Api.Sip;

/// <summary>
/// Faz o áudio passar pelo nó de mídia: troca o endereço (c=) e a porta do m=audio pelos do relay.
/// Outras mídias (vídeo, segundo áudio) são desligadas (porta 0), e candidatos ICE e a=rtcp são removidos
/// para os softphones não tentarem um caminho direto. O RTCP vai na porta seguinte à do RTP (padrão).
/// </summary>
public static class SdpRewriter
{
    private static readonly string[] DroppedAttributes =
        ["a=candidate", "a=end-of-candidates", "a=remote-candidates", "a=ice-", "a=rtcp:"];

    public static string PointTo(string sdp, string host, int port)
    {
        if (string.IsNullOrEmpty(sdp)) return sdp;

        var eol = sdp.Contains("\r\n", StringComparison.Ordinal) ? "\r\n" : "\n";
        var output = new List<string>();
        var audioDone = false;

        foreach (var line in sdp.Split(eol))
        {
            if (line.StartsWith("c=IN IP4 ", StringComparison.Ordinal) || line.StartsWith("c=IN IP6 ", StringComparison.Ordinal))
            {
                // c=0.0.0.0 é "em espera" no estilo antigo (RFC 2543): mantém
                var address = line[9..].Split('/')[0].Trim();
                output.Add(address == "0.0.0.0" ? line : $"c=IN IP4 {host}");
                continue;
            }

            if (line.StartsWith("m=", StringComparison.Ordinal))
            {
                var parts = line.Split(' ');
                if (parts.Length >= 2 && parts[1] != "0")
                {
                    if (parts[0] == "m=audio" && !audioDone)
                    {
                        parts[1] = port.ToString(System.Globalization.CultureInfo.InvariantCulture);
                        audioDone = true;
                    }
                    else parts[1] = "0"; // o relay só leva um fluxo de áudio
                }
                output.Add(string.Join(' ', parts));
                continue;
            }

            if (DroppedAttributes.Any(a => line.StartsWith(a, StringComparison.Ordinal))) continue;
            output.Add(line);
        }

        return string.Join(eol, output);
    }
}
