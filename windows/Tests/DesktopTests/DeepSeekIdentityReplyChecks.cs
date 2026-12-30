using System;
using System.Collections.Generic;
using System.Text.Json;
using CodexPacer.Windows;

internal static class DeepSeekIdentityReplyChecks
{
    internal static void Run()
    {
        string identity = new('1', 64);
        var payload = new Dictionary<string, object?> {
            ["state"] = "ok", ["normal"] = new[] { "90" }, ["bonus"] = new[] { "1" },
            ["sessionFingerprint"] = identity, ["userToken"] = "SYNTHETIC_PRIVATE_TOKEN"
        };
        DeepSeekWebReply Parse() => DeepSeekWebReply.FromPage(JsonSerializer.SerializeToElement(payload));
        var valid = Parse();
        if (valid.State != "ok" || valid.SessionFingerprint != identity || valid.Normal?[0] != "90" || valid.Bonus?[0] != "1")
            throw new InvalidOperationException("The bounded identity and original wallet values must survive the reply");
        if (JsonSerializer.Serialize(valid).Contains("SYNTHETIC_PRIVATE_TOKEN", StringComparison.Ordinal))
            throw new InvalidOperationException("The page token cannot leave the reply whitelist");
        foreach (object? malformed in new object?[] { null, 123, new string('1', 63), new string('1', 65), new string('g', 64), new string('中', 64), new { value = identity } }) {
            payload["sessionFingerprint"] = malformed;
            if (Parse().State != "invalid") throw new InvalidOperationException("A malformed session digest was accepted");
        }
        payload.Remove("sessionFingerprint");
        if (Parse() is not { State: "ok", SessionFingerprint: null })
            throw new InvalidOperationException("Legacy numeric replies must still parse; Core requires identity before publishing a web balance");
        payload["sessionFingerprint"] = identity;
        payload["normalUSD"] = new[] { "12.30", "NaN", "-1", "1e9", new string('0', 65) };
        payload["bonusUSD"] = new[] { "0.15" };
        payload["alertEnabledUSD"] = true;
        payload["alertBoundUSD"] = "2.50";
        var reply = JsonSerializer.SerializeToElement(Parse());
        if (reply.GetProperty("normalUSD").GetArrayLength() != 1 || reply.GetProperty("normalUSD")[0].GetString() != "12.3"
            || reply.GetProperty("bonusUSD")[0].GetString() != "0.15" || !reply.GetProperty("alertEnabledUSD").GetBoolean()
            || reply.GetProperty("alertBoundUSD").GetString() != "2.5" || reply.GetProperty("normal")[0].GetString() != "90")
            throw new InvalidOperationException("Both wallets and the dollar alert must reach the engine under their original keys");
        payload["alertEnabledUSD"] = "true"; payload["alertBoundUSD"] = "Infinity";
        if (Parse() is not { State: "ok", AlertEnabledUSD: false, AlertBoundUSD: null })
            throw new InvalidOperationException("Only a boolean and a bounded amount can set the dollar alert");
        payload["normalUSD"] = new string[65];
        if (Parse().State != "invalid") throw new InvalidOperationException("The dollar wallet exceeded the list limit");
        payload["normalUSD"] = Array.Empty<string>(); payload["bonusUSD"] = "10";
        if (Parse().State != "invalid") throw new InvalidOperationException("A scalar dollar bonus was accepted");
    }
}
