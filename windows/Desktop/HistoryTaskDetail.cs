using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Threading;

namespace CodexPacer.Windows;

internal sealed partial class HistoryTaskDetail : HistoryPage
{
    private readonly Button back;
    private readonly TextBlock title, subtitle;
    private HistoryTaskRequest request;

    internal HistoryTaskDetail(IHistoryHost host, HistoryPageLink link, HistoryTaskQuery? filter) : base(host, HistorySlot.Task)
    {
        request = new(link.Id, link.Day, link.Last, Provider: filter?.Provider,
            Project: host.HideProjects ? null : filter?.Project, Host: host.HideProjects ? null : filter?.Host);
        title = HistoryControls.Value(host.Ui.Text("activity.hidden_name"), 22);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);
        subtitle = HistoryControls.Text("", 12.5, true);
        back = new HistoryControls(host.Format).Arrow(false, () => host.Back());
        AutomationProperties.SetName(back, Labels.Text("back"));
        AutomationProperties.SetAutomationId(back, "history.task.back");
    }

    protected override void OnOpen() => SetHeader(HistoryControls.Row(12, 1, back, HistoryControls.Stack(3, title, subtitle)));

    internal void FocusBack()
    {
        _ = Dispatcher.InvokeAsync(() =>
        {
            if (IsOpen && back.IsVisible && Host.Owner.IsActive) back.Focus();
        }, DispatcherPriority.Loaded);
    }

    protected override void OnSourcesChanged()
    {
        if (Host.HideProjects) request = request with { Project = null, Host = null };
        title.Text = Host.Ui.Text("activity.hidden_name");
        subtitle.Text = "";
    }

    protected override Task Load() => Read((client, token) => client.TaskAsync(request, token), reply =>
    {
        if (reply.Unchanged) return;
        title.Text = Host.HideProjects ? Host.Ui.Text("activity.hidden_name") :
            reply.Title ?? reply.Page?.Task.Project ?? Host.Ui.Text("activity.hidden_name");
        subtitle.Text = reply.Page is { } page ? Host.ProviderName(page.Task.Provider) + " · " + Format.Times(page.Task) : "";
        Body.Children.Clear();
        Body.Children.Add(reply.Page == null ? HistoryControls.Note(Labels.Text("emptyTask"))
            : HistoryControls.Card(HistoryControls.Fact(Labels.Text("requests"), Format.Count(reply.Page.Count))));
    });
}
