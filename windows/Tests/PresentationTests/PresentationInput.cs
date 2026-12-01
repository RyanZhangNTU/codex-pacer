using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Input;
using CodexPacer.Windows;

internal static class PresentationInput
{
    private static readonly HashSet<string> skipped = [];
    internal static int SkippedCount => skipped.Count;
    internal static bool Background => PresentationTestDisplay.Current != null;

    // Count a named check once across languages, themes and surfaces.
    internal static bool SkipForeground(string check)
    {
        if (!Background) return false;
        if (skipped.Add(check)) Console.WriteLine($"SKIP {check}: needs the foreground/real input");
        return true;
    }

    internal static void KeyDown(UIElement target, Key key)
    {
        var args = new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(target), 0, key)
            { RoutedEvent = Keyboard.PreviewKeyDownEvent };
        target.RaiseEvent(args);
        if (!args.Handled) { args.RoutedEvent = Keyboard.KeyDownEvent; target.RaiseEvent(args); }
    }
}
