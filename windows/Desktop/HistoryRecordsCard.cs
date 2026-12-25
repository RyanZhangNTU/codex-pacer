using System.Threading.Tasks;
using System.Windows.Automation;
using System.Windows.Controls;

namespace CodexPacer.Windows;

internal sealed partial class HistoryRecordsCard : HistoryPage
{
    internal const string Anchor = "history.records";
    internal HistoryRecordsCard(IHistoryHost host) : base(host, HistorySlot.Records)
    {
        string name = host.Ui.Text("history.record");
        AutomationProperties.SetAutomationId(this, Anchor);
        AutomationProperties.SetName(this, name);
        var title = HistoryControls.Text(name, 12, true, System.Windows.FontWeights.SemiBold);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2);
        title.Margin = new(4, 0, 4, 8);
        Children.Insert(0, title);
    }

    protected override Task Load() => Read((client, token) => client.RecordsAsync(token), reply =>
    {
        Body.Children.Clear();
        Body.Children.Add(HistoryControls.Card(new HistoryControls(Format).Line("keep",
            Labels.Text("days", Format.Count(reply.Retention)), divided: false)));
    });
}
