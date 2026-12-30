using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private const double WidePageWidth = 900;
    private string? overviewKey;

    private void Widen() { form.MaxWidth = headerColumn.MaxWidth = WidePageWidth; }

    private void ClearOverview()
    {
        overviewKey = null;
        ClearBanners();
    }

    private void RefreshOverview()
    {
        RefreshOverviewBanners();
        if (historyPage is not HistoryOverviewPage { IsOpen: true } overview) return;
        // Browser sign-in can change before the next engine snapshot.
        string key = harnessAccounts == null ? "" : string.Join("|", harnessAccounts.All.Select(account =>
            $"{account.Provider}/{account.State}/{account.Busy}/{account.CanDisconnect}/{account.Reading != null}"));
        if (overviewKey == key) return;
        overviewKey = key;
        overview.RefreshServices();
    }

    internal HarnessAccountConnection? OverviewAccount(string provider) => harnessAccounts?[provider];

    internal static Border IslandCard(UIElement child, Thickness? padding = null)
    {
        return new Border { Background = PacerPalette.Light ? PacerPalette.Ink(242, 242, 245) : new SolidColorBrush(Color.FromRgb(36, 36, 40)), BorderBrush = PacerPalette.Overlay(18),
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(14), Padding = padding ?? new Thickness(16, 14, 16, 14), Child = child, Margin = new Thickness(0, 0, 0, 12) };
    }
}
