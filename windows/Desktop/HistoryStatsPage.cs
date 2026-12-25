using System.Threading.Tasks;
using System.Windows.Automation;
using System.Windows.Controls;

namespace CodexPacer.Windows;

internal sealed partial class HistoryStatsPage(IHistoryHost host) : HistoryPage(host, HistorySlot.Stats)
{
    protected override Task Load() => Read((client, token) => client.StatsAsync(new(), token), reply =>
    {
        var overview = reply.Overview;
        var open = new Button { Content = Labels.Text("tasks") };
        AutomationProperties.SetAutomationId(open, "history.stats.tasks");
        AutomationProperties.SetName(open, Labels.Text("tasks"));
        open.Click += async (_, _) => await Host.OpenTasks(new(HistoryTaskRange.Span(overview.Start, overview.End)));
        Body.Children.Clear();
        Body.Children.Add(HistoryControls.Card(HistoryControls.Row(12, 0,
            HistoryControls.Fact(overview.Title, Format.Count(overview.Usage?.Tasks ?? 0)), open)));
    });
}
