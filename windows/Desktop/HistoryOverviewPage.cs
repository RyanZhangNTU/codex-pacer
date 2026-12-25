using System.Linq;
using System.Threading.Tasks;
using System.Windows.Automation;
using System.Windows.Controls;

namespace CodexPacer.Windows;

internal sealed partial class HistoryOverviewPage : HistoryPage
{
    internal HistoryOverviewPage(IHistoryHost host) : base(host, HistorySlot.Overview)
    {
        // Keep the existing Overview until its replacement takes over the cards.
        if (host.Owner is SettingsWindow window) window.BuildOverview();
    }

    protected override Task Load() => Read((client, token) => client.OverviewAsync(cancellation: token), reply =>
    {
        if (reply.Unchanged) return;
        Body.Children.Clear();
        Body.Children.Add(HistoryControls.Fact(Labels.Text("tasks"), Format.Count(reply.Active)));
        if (reply.Cards.FirstOrDefault(c => c.Page != null)?.Page is { } link)
        {
            var open = new Button { Content = Labels.Text("wholeTask") };
            AutomationProperties.SetName(open, Labels.Text("wholeTask"));
            AutomationProperties.SetAutomationId(open, "history.overview.open");
            open.Click += (_, _) => { if (IsOpen) Host.OpenTask(link); };
            Body.Children.Add(open);
        }
    });
}
