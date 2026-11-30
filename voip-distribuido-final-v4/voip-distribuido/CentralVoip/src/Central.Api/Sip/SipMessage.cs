using System.Net;
using System.Text;
using System.Text.RegularExpressions;

namespace Central.Api.Sip;

/// <summary>Mensagem SIP (RFC 3261) mínima: request ou response, cabeçalhos em ordem e corpo (SDP) opaco.</summary>
public sealed class SipMessage
{
    public bool IsRequest { get; set; }
    public string Method { get; set; } = "";
    public string RequestUri { get; set; } = "";
    public int StatusCode { get; set; }
    public string Reason { get; set; } = "";
    public List<KeyValuePair<string, string>> Headers { get; } = [];
    public string Body { get; set; } = "";

    private static readonly Dictionary<string, string> Compact = new(StringComparer.OrdinalIgnoreCase)
    {
        ["v"] = "Via", ["f"] = "From", ["t"] = "To", ["i"] = "Call-ID", ["m"] = "Contact",
        ["l"] = "Content-Length", ["c"] = "Content-Type", ["k"] = "Supported",
    };

    // ---------- parse / serialize ----------

    public static SipMessage? TryParse(byte[] data)
    {
        if (data.Length < 12) return null; // keep-alives (CRLF) e lixo
        var raw = Encoding.UTF8.GetString(data);
        var split = raw.IndexOf("\r\n\r\n", StringComparison.Ordinal);
        var head = split < 0 ? raw : raw[..split];
        var lines = head.Split("\r\n");
        var first = lines[0].Split(' ', 3);
        var msg = new SipMessage { Body = split < 0 ? "" : raw[(split + 4)..] };

        if (lines[0].StartsWith("SIP/2.0 ", StringComparison.Ordinal))
        {
            if (first.Length < 2 || !int.TryParse(first[1], out var code)) return null;
            msg.StatusCode = code;
            msg.Reason = first.Length > 2 ? first[2] : "";
        }
        else
        {
            if (first.Length < 3 || !first[2].StartsWith("SIP/2.0", StringComparison.Ordinal)) return null;
            msg.IsRequest = true;
            msg.Method = first[0].ToUpperInvariant();
            msg.RequestUri = first[1];
        }

        for (var i = 1; i < lines.Length; i++)
        {
            var line = lines[i];
            if (line.Length == 0) continue;
            if ((line[0] == ' ' || line[0] == '\t') && msg.Headers.Count > 0) // continuação de linha
            {
                var last = msg.Headers[^1];
                msg.Headers[^1] = new(last.Key, last.Value + " " + line.Trim());
                continue;
            }
            var colon = line.IndexOf(':');
            if (colon <= 0) continue;
            var name = line[..colon].Trim();
            if (Compact.TryGetValue(name, out var full)) name = full;
            msg.Headers.Add(new(name, line[(colon + 1)..].Trim()));
        }
        return msg;
    }

    public byte[] ToBytes()
    {
        var sb = new StringBuilder();
        sb.Append(IsRequest ? $"{Method} {RequestUri} SIP/2.0\r\n" : $"SIP/2.0 {StatusCode} {Reason}\r\n");
        foreach (var h in Headers)
            if (!h.Key.Equals("Content-Length", StringComparison.OrdinalIgnoreCase))
                sb.Append(h.Key).Append(": ").Append(h.Value).Append("\r\n");
        sb.Append("Content-Length: ").Append(Encoding.UTF8.GetByteCount(Body)).Append("\r\n\r\n").Append(Body);
        return Encoding.UTF8.GetBytes(sb.ToString());
    }

    public SipMessage Clone()
    {
        var c = new SipMessage
        {
            IsRequest = IsRequest, Method = Method, RequestUri = RequestUri,
            StatusCode = StatusCode, Reason = Reason, Body = Body,
        };
        c.Headers.AddRange(Headers);
        return c;
    }

    // ---------- cabeçalhos ----------

    private static bool Is(KeyValuePair<string, string> h, string name) =>
        h.Key.Equals(name, StringComparison.OrdinalIgnoreCase);

    public string? Get(string name) => Headers.FirstOrDefault(h => Is(h, name)).Value;
    public IEnumerable<string> GetAll(string name) => Headers.Where(h => Is(h, name)).Select(h => h.Value);
    public void Remove(string name) => Headers.RemoveAll(h => Is(h, name));
    public void AddFirst(string name, string value) => Headers.Insert(0, new(name, value));

    public void Set(string name, string value)
    {
        var i = Headers.FindIndex(h => Is(h, name));
        if (i < 0) { Headers.Add(new(name, value)); return; }
        Headers[i] = new(name, value);
        for (var j = Headers.Count - 1; j > i; j--) if (Is(Headers[j], name)) Headers.RemoveAt(j);
    }

    public string CallId => Get("Call-ID") ?? "";

    public (int Number, string Method) CSeq
    {
        get
        {
            var p = (Get("CSeq") ?? "").Split(' ', StringSplitOptions.RemoveEmptyEntries);
            return p.Length == 2 && int.TryParse(p[0], out var n) ? (n, p[1].ToUpperInvariant()) : (0, "");
        }
    }

    public string? ToTag => TagOf(Get("To"));
    public static string? TagOf(string? header)
    {
        if (header is null) return null;
        var m = Regex.Match(header, @";\s*tag=([^;>\s]+)", RegexOptions.IgnoreCase);
        return m.Success ? m.Groups[1].Value : null;
    }

    /// <summary>Usuário (ramal) de um URI SIP ou de um cabeçalho From/To/Contact.</summary>
    public static string? UserOf(string? uriOrHeader)
    {
        if (uriOrHeader is null) return null;
        var m = Regex.Match(uriOrHeader, @"sips?:([^@;>\s:]+)@", RegexOptions.IgnoreCase);
        return m.Success ? m.Groups[1].Value : null;
    }

    // ---------- Via ----------

    public string? TopVia => Get("Via")?.Split(',')[0].Trim();

    public void PopTopVia()
    {
        var i = Headers.FindIndex(h => Is(h, "Via"));
        if (i < 0) return;
        var parts = Headers[i].Value.Split(',', 2);
        if (parts.Length == 2) Headers[i] = new("Via", parts[1].Trim());
        else Headers.RemoveAt(i);
    }

    public static string? BranchOf(string? via)
    {
        if (via is null) return null;
        var m = Regex.Match(via, @";\s*branch=([^;,\s]+)", RegexOptions.IgnoreCase);
        return m.Success ? m.Groups[1].Value : null;
    }

    /// <summary>Preenche rport/received no Via de topo, para respostas chegarem ao endereço de origem real (NAT/Docker).</summary>
    public static string WithReceived(string via, IPEndPoint from)
    {
        via = Regex.Replace(via, @";\s*received=[^;,\s]+", "", RegexOptions.IgnoreCase);
        via = Regex.IsMatch(via, @";\s*rport", RegexOptions.IgnoreCase)
            ? Regex.Replace(via, @";\s*rport(=\d*)?", $";rport={from.Port}", RegexOptions.IgnoreCase)
            : via;
        return $"{via};received={from.Address}";
    }

    // ---------- fábrica de respostas ----------

    public static SipMessage CreateResponse(SipMessage req, int code, string reason, string? toTag = null, IPEndPoint? receivedFrom = null)
    {
        var r = new SipMessage { StatusCode = code, Reason = reason };
        var first = true;
        foreach (var via in req.GetAll("Via"))
        {
            r.Headers.Add(new("Via", first && receivedFrom is not null ? WithReceived(via, receivedFrom) : via));
            first = false;
        }
        foreach (var name in new[] { "From", "To", "Call-ID", "CSeq" })
        {
            var v = req.Get(name);
            if (v is null) continue;
            if (name == "To" && toTag is not null && TagOf(v) is null) v += ";tag=" + toTag;
            r.Headers.Add(new(name, v));
        }
        return r;
    }
}
