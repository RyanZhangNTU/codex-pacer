using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;

namespace CodexPacer.Windows;

internal sealed partial class HistoryTasksPage : HistoryPage
{
    internal HistoryTaskQuery Filter { get; private set; }
    private string? revision;

    internal HistoryTasksPage(IHistoryHost host, HistoryTaskQuery filter) : base(host, HistorySlot.Tasks)
    {
        Filter = filter;
        ResetFilter();
    }

    private void ResetFilter()
    {
        revision = null;
        if (Host.HideProjects) Filter = Filter with { Project = null, Host = null, Text = null,
            Source = Filter.Source?.Kind == "machine" ? null : Filter.Source };
    }
    protected override void OnSourcesChanged() => ResetFilter();

    protected override Task Load() => Read((client, token) => client.TasksAsync(Filter, cancellation: token), reply =>
    {
        if (reply.Unchanged) return;
        if (reply.SourceDropped) Filter = Filter with { Source = null };
        if (revision == reply.Revision) return;
        revision = reply.Revision;
        Body.Children.Clear();
        Body.Children.Add(HistoryControls.Fact(Labels.Text("tasks"), Format.Count(reply.Count)));
        int index = 0;
        foreach (var row in reply.Running.Concat(reply.Rows.Where(r => !reply.Running.Any(a => a.Task.Id == r.Task.Id && a.Task.Day == r.Task.Day))))
        {
            var task = row.Task;
            string title = Host.HideProjects ? Host.Ui.Text("activity.hidden_name") :
                row.Title ?? task.Project ?? Host.Ui.Text("activity.hidden_name");
            var button = new Button { Content = HistoryControls.Row(10, 0, HistoryControls.Text(title), HistoryControls.Note(Format.Times(task))),
                HorizontalContentAlignment = HorizontalAlignment.Stretch };
            button.SetResourceReference(StyleProperty, "SettingsRowButton");
            AutomationProperties.SetAutomationId(button, "history.tasks.open." + index++);
            AutomationProperties.SetName(button, title + ", " + Format.Times(task));
            button.Click += (_, _) => { if (IsOpen) Host.OpenTask(new(task.Id, task.Day, task.Last), Filter); };
            Body.Children.Add(button);
        }
    });
}
