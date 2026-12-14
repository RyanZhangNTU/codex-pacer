using System.Collections.Generic;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;

namespace CodexPacer.Windows;

internal sealed class IslandWindowAutomationPeer(IslandWindow owner) : WindowAutomationPeer(owner), IExpandCollapseProvider
{
    protected override Rect GetBoundingRectangleCore() => ((IslandWindow)Owner).VisibleScreenBounds;
    protected override bool IsOffscreenCore() => owner.TaskbarPreparing || base.IsOffscreenCore();
    protected override List<AutomationPeer>? GetChildrenCore()
    {
        if (!owner.IsVisible || owner.TaskbarPreparing) return [];
        if (owner.ShowingAlert) return [UIElementAutomationPeer.CreatePeerForElement(owner.AlertAction)];
        if (owner.ShowsHiddenIsland) return [UIElementAutomationPeer.CreatePeerForElement(owner.HiddenAction)];
        var children = base.GetChildrenCore();
        if (UIElementAutomationPeer.FromElement(owner.HiddenAction) is { } hidden) children?.Remove(hidden);
        if (UIElementAutomationPeer.FromElement(owner.AlertAction) is { } alert) children?.Remove(alert);
        return children;
    }
    public override object? GetPattern(PatternInterface patternInterface)
        => patternInterface == PatternInterface.ExpandCollapse ? this : base.GetPattern(patternInterface);
    ExpandCollapseState IExpandCollapseProvider.ExpandCollapseState
        => owner.IsExpandedForAutomation ? ExpandCollapseState.Expanded : ExpandCollapseState.Collapsed;
    void IExpandCollapseProvider.Expand() => owner.Reveal();
    void IExpandCollapseProvider.Collapse() => owner.CollapseForAutomation();
}
