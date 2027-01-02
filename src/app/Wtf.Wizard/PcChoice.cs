using System.Text.Json;
using System.Text.RegularExpressions;

namespace Wtf.Wizard;

/// <summary>A PC the database knows, as the installer describes it.</summary>
internal sealed record KnownPc(string Name, string Label, string Description);

/// <summary>Which PC this is, in the installer's words (Get-PcQuestion in PcIdentity.psm1). No <see cref="Selected"/>: a name of its own.</summary>
internal sealed record PcQuestion(string Title, string Text, string? Selected, string Proposed, IReadOnlyList<KnownPc> Pcs, string NewLabel, string NewDescription);

/// <summary>What the installer found out about this PC in the database (the operation <c>pcs</c>, or an install that stopped to ask).</summary>
internal sealed partial class PcLookup
{
    public const string NameProblem = "Use letters, digits, hyphens, dots and underscores, at most 64. It starts and ends with a letter or a digit.";

    private PcLookup(JsonElement data)
    {
        Checked = data.TryGetProperty("checked", out var c) && c.ValueKind == JsonValueKind.True;
        Action = Text(data, "action");
        Question = Read(data, "question");
        Choose = Read(data, "choose");
    }

    /// <summary>Null when this is no such answer.</summary>
    public static PcLookup? From(JsonElement data) =>
        data.ValueKind == JsonValueKind.Object && data.TryGetProperty("checked", out _) && data.TryGetProperty("action", out _) ? new(data) : null;

    /// <summary>False: no login could read the database, or the look-up failed, so nobody knows whether it knows this PC.</summary>
    public bool Checked { get; }

    /// <summary>What an install would do: keep, register, continue, ask or stop.</summary>
    public string Action { get; }

    /// <summary>The installer cannot decide it.</summary>
    public PcQuestion? Question { get; }

    /// <summary>The other PCs, for somebody who wants to continue one; null without one.</summary>
    public PcQuestion? Choose { get; }

    /// <summary>The installer's own rule for names (Get-PcNameProblem in Wtf.Common.psm1).</summary>
    public static bool IsName(string name) => name.Length is > 0 and <= 64 && Name().IsMatch(name);

    [GeneratedRegex(@"^(?=[\p{L}\p{N}])[\p{L}\p{M}\p{N}_.-]*[\p{L}\p{M}\p{N}]\z", RegexOptions.CultureInvariant)]
    private static partial Regex Name();

    private static string Text(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";

    private static PcQuestion? Read(JsonElement data, string name)
    {
        if (!data.TryGetProperty(name, out var q) || q.ValueKind != JsonValueKind.Object) return null;
        var pcs = q.TryGetProperty("options", out var list) && list.ValueKind == JsonValueKind.Array
            ? list.EnumerateArray().Select(o => new KnownPc(Text(o, "name"), Text(o, "label"), Text(o, "description"))).Where(p => p.Name.Length > 0).ToArray()
            : [];
        var selected = Text(q, "selected");
        var own = q.TryGetProperty("new", out var n) ? n : default;
        return new(Text(q, "title"), Text(q, "text"), pcs.Any(p => p.Name == selected) ? selected : null, Text(q, "proposed"), pcs, Text(own, "label"), Text(own, "description"));
    }
}

/// <summary>The part of the answers that says which PC this is.</summary>
internal sealed partial class SetupModel
{
    /// <summary>What <see cref="PcAnswer"/> is besides the name of a PC: as the installer decides, or a name of its own.</summary>
    public const string PcAsIs = "", PcNew = "*";

    /// <summary>What the database knows; null until it was looked at.</summary>
    public PcLookup? Pcs { get; private set; }

    /// <summary>The PC whose history goes on here, by name, or <see cref="PcAsIs"/> or <see cref="PcNew"/>.</summary>
    public string PcAnswer { get; set; } = PcAsIs;

    /// <summary>The name of its own.</summary>
    public string PcName { get; set; } = "";

    /// <summary>A login that can read the database, when the one setup was given can only write. Not kept.</summary>
    public string ReadUsername { get; set; } = "";
    public string ReadPassword { get; set; } = "";
    public string ReadToken { get; set; } = "";

    private bool HasReadLogin => InfluxMajor >= 2 ? ReadToken.Length > 0 : ReadUsername.Trim().Length > 0;

    /// <summary>A new install with a login that can only write: another login can tell whether the database knows this PC. With a question there is no need: this login can read, and the look-up failed.</summary>
    public bool AsksReadLogin => Action == SetupAction.Remote && Pcs is { Checked: false, Question: null };

    private bool AsksPc => Installs && (AsksReadLogin || Pcs?.Question is not null);

    /// <summary>Takes over what the installer found out. False when that was nothing about PCs. The answers start from it again.</summary>
    /// <param name="choose">The person came to pick another PC: nothing is preselected.</param>
    public bool UsePcs(JsonElement data, bool choose = false)
    {
        if (PcLookup.From(data) is not { } found) return false;
        Pcs = found;
        var q = found.Question ?? (choose ? found.Choose : null);
        PcAnswer = q is null || (choose && found.Question is null) ? PcAsIs : q.Selected ?? PcNew;
        PcName = q?.Proposed ?? "";
        return true;
    }

    /// <summary>Another database or account: what was found out does not hold for it.</summary>
    public void ForgetPcs()
    {
        Pcs = null;
        PcAnswer = PcAsIs;
        PcName = "";
    }

    /// <summary>Which PC this is for the database, with the answers so far.</summary>
    /// <param name="name">A name to look up, or null.</param>
    public SetupRequest PcRequest(string? name = null) => ForPcs(Build("pcs"), name);

    internal static SetupRequest ForPcs(SetupRequest from, string? name)
    {
        var r = new SetupRequest("pcs");
        foreach (var (k, v) in from.Parameters) if (k is not ("PcName" or "ContinuePc")) r.Parameters[k] = v;
        foreach (var (k, v) in from.Secrets) r.Secrets[k] = v;
        if (name is not null) r.Parameters["PcName"] = name;
        return r;
    }

    private AnswerProblem? CheckPc()
    {
        if (PcAnswer == PcNew && !PcLookup.IsName(PcName.Trim())) return new(PcLookup.NameProblem, nameof(PcName));
        return null;
    }

    private void AddPc(SetupRequest r)
    {
        if (!Installs) return;
        if (PcAnswer == PcNew) r.Parameters["PcName"] = PcName.Trim();
        else if (PcAnswer != PcAsIs) r.Parameters["ContinuePc"] = PcAnswer;
        if (!HasReadLogin) return;
        if (InfluxMajor >= 2) r.Secrets["ReadToken"] = ReadToken;
        else
        {
            r.Parameters["ReadUsername"] = ReadUsername.Trim();
            r.Secrets["ReadPassword"] = ReadPassword;
        }
    }

    /// <summary>For the summary; null when nothing was asked.</summary>
    private string? PcSummary => PcAnswer == PcNew ? $"stored as {PcName.Trim()}" : PcAnswer != PcAsIs ? $"continues the history of {PcAnswer}" : null;
}
