namespace CodexPacer.Windows;

internal sealed record CompactReadingId(string Provider, string Measure, string? Bucket = null);

// Core normalizes these choices before returning the configuration.
internal sealed record CompactChoices
{
    internal const int ByteLimit = 4096;
    internal static CompactChoices Default { get; } = new();
    public string MultiRing { get; init; } = "average";
    public string MultiCore { get; init; } = "count";
    public bool EndMark { get; init; } = true;
    public string StatusShow { get; init; } = "urgent";
    public string StatusWidth { get; init; } = "medium";
    public string RateMeasure { get; init; } = "total";
    public string FirstOutput { get; init; } = "latest";
    public string ClockShow { get; init; } = "always";
    public string WarningStyle { get; init; } = "capsule";
    public int WarningLimit { get; init; } = 2;

}
