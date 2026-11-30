using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Threading;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    private sealed record EndedTurn(string Row, string? Turn, double? Started, string Phase);
    private readonly List<EndedTurn> queuedEndings = [];
    private readonly Queue<string> seenEndingNotices = new();
    private readonly DispatcherTimer endingDwell = new() { Interval = TimeSpan.FromSeconds(5) };
    private EndedTurn? previewEnding;
    private int previewIndex;
    private int pageBeforePreview;
    private double scrollBeforePreview;
    private Point pointerBeforePreview;
    private bool scrollToEnding;

    private bool CanPreviewEnding => compactPreferences.ExpandOnTaskEnd && IsVisible && presence.Present &&
        !presentationStopped && !updateInputSuspended && move == null && !pinned && !MoreButton.ContextMenu.IsOpen &&
        (!expanded || previewEnding != null);

    private void InitializeEndingPreview()
    {
        endingDwell.Tick += (_, _) => CloseEndingPreview();
        PreviewMouseMove += (_, _) =>
        {
            // Growing under a stationary pointer also raises WPF mouse events.
            if (previewEnding != null && PointerPixels() != pointerBeforePreview) ReleaseEndingPreview();
        };
        PreviewMouseDown += (_, _) => ReleaseEndingPreview();
        PreviewMouseWheel += (_, _) => ReleaseEndingPreview();
        PreviewKeyDown += (_, _) => ReleaseEndingPreview();
        GotKeyboardFocus += (_, _) => ReleaseEndingPreview();
    }

    // Notices last for one engine frame. Capture their turns before the UI coalesces frames.
    private void CaptureEndings(EngineSnapshot snapshot)
    {
        if (snapshot.Demo) return;
        foreach (var notice in snapshot.Notices)
        {
            if (notice.EndedRowId(snapshot) is not string id || seenEndingNotices.Contains(notice.Id)) continue;
            if (seenEndingNotices.Count == 256) seenEndingNotices.Dequeue();
            seenEndingNotices.Enqueue(notice.Id);
            if (!CanPreviewEnding) continue;
            var task = snapshot.Tasks.First(value => value.Id == id);
            if (queuedEndings.Count == 256) queuedEndings.RemoveAt(0);
            queuedEndings.Add(new(id, task.TurnId, task.StartedAt, notice.Kind));
        }
    }

    private bool TryLocateEnding(EndedTurn ending, EngineSnapshot snapshot, out int rowIndex)
    {
        rowIndex = -1;
        if (!snapshot.Tasks.Any(task => task.Id == ending.Row && task.TurnId == ending.Turn &&
            (ending.Turn != null || task.StartedAt == ending.Started) && task.Phase == ending.Phase)) return false;
        for (int index = 0; index < rows.Count; index++)
            if (rows[index].Id == ending.Row && rows[index].Phase == ending.Phase && rows[index].Unread)
            { rowIndex = index; return true; }
        return false;
    }

    private void PresentEndingPreview(EngineSnapshot snapshot)
    {
        try
        {
            if (queuedEndings.Count == 0 && previewEnding == null) return;
            if (snapshot.Demo || !CanPreviewEnding || panel?.Sections.Any(section => section.Kind == "tasks") != true)
            { CloseEndingPreview(); return; }

            // Several tasks may finish between paints. Prefer the newest one still on the list.
            EndedTurn? ending = null;
            int rowIndex = -1;
            for (int index = queuedEndings.Count - 1; index >= 0; index--)
                if (TryLocateEnding(queuedEndings[index], snapshot, out rowIndex)) { ending = queuedEndings[index]; break; }
            if (ending == null)
            {
                if (previewEnding == null) return;
                if (!TryLocateEnding(previewEnding, snapshot, out rowIndex)) { CloseEndingPreview(); return; }
            }
            else
            {
                if (previewEnding == null)
                {
                    pageBeforePreview = page;
                    scrollBeforePreview = ExpandedScroll.VerticalOffset;
                    pointerBeforePreview = PointerPixels();
                }
                previewEnding = ending;
                scrollToEnding = true;
                endingDwell.Stop(); endingDwell.Start();
            }
            scrollToEnding |= rowIndex != previewIndex;
            previewIndex = rowIndex;
            int targetPage = rowIndex / PageSize;
            if (page != targetPage)
            {
                page = targetPage;
                panelDirty = true;
                scrollToEnding = true;
            }
            if (!expanded) SetExpanded(true);
            else if (panelDirty) { RefreshDirtyPanel(); Relayout(); }
            if (!rendering && lastFrame.Finished) ScrollToPreviewEnding();
        }
        finally { queuedEndings.Clear(); }
    }

    private void ScrollToPreviewEnding()
    {
        if (!scrollToEnding || previewEnding == null || currentPage == null) return;
        var target = TaskRowsIn(currentPage).FirstOrDefault(row => ((TaskRowState)row.DataContext).Value.Id == previewEnding.Row);
        if (target == null) return;
        scrollToEnding = false;
        target.BringIntoView();
    }

    // User input transfers the open panel, including its current page, to the usual controls.
    private void ReleaseEndingPreview()
    {
        queuedEndings.Clear();
        if (previewEnding == null) return;
        endingDwell.Stop();
        previewEnding = null;
        scrollToEnding = false;
    }

    private void CloseEndingPreview()
    {
        if (previewEnding == null) { queuedEndings.Clear(); return; }
        ReleaseEndingPreview();
        page = Math.Clamp(pageBeforePreview, 0, PageCount - 1);
        panelDirty = true;
        SetExpanded(false);
        ExpandedScroll.ScrollToVerticalOffset(scrollBeforePreview);
        occlusion?.Request();
    }
}
