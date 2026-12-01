using System;
using System.Collections.Concurrent;
using System.Threading;
using System.Windows.Automation;
using CodexPacer.Windows;

// The synthetic engine runs this UIA client outside the WPF process, like a screen reader.
internal sealed class AlertNotificationListener : IDisposable
{
    private readonly BlockingCollection<AlertNotification> received = new();
    private AutomationElement? island;
    private int count;
    internal int Count => Volatile.Read(ref count);

    internal AlertSubscription Subscribe(IntPtr window)
    {
        island = AutomationElement.FromHandle(window);
        var cache = new CacheRequest();
        cache.Add(AutomationElement.AutomationIdProperty);
        using (cache.Activate())
            Automation.AddAutomationEventHandler(AutomationElement.NotificationEvent, island, TreeScope.Children, OnNotification);
        var selected = PresentationTestDisplay.Current?.Monitor.DeviceName;
        return new(selected, selected == null ? null : System.Windows.Forms.Screen.FromHandle(window).DeviceName);
    }

    private void OnNotification(object sender, AutomationEventArgs args)
    {
        var notification = (NotificationEventArgs)args;
        Interlocked.Increment(ref count);
        received.Add(new(((AutomationElement)sender).Cached.AutomationId, notification.NotificationKind,
            notification.NotificationProcessing, notification.DisplayString, notification.ActivityId));
    }

    internal AlertNotification Next() => received.TryTake(out var entry, PresentationWait.Limit)
        ? entry : throw new TimeoutException("The island did not send a UIA notification.");

    public void Dispose()
    {
        if (island == null) return;
        Automation.RemoveAutomationEventHandler(AutomationElement.NotificationEvent, island, OnNotification);
        island = null;
    }
}

internal sealed record AlertSubscription(string? SelectedDisplay, string? WindowDisplay);

internal sealed record AlertNotification(string Source, AutomationNotificationKind Kind,
    AutomationNotificationProcessing Processing, string Text, string Activity)
{
    internal bool Matches(string announcement) => announcement.Length > 0 && this == new AlertNotification(
        "island.alert", AutomationNotificationKind.Other, AutomationNotificationProcessing.MostRecent, announcement, "island.alert");
}
