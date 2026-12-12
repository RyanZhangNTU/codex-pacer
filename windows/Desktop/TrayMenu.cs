using System;
using System.Threading.Tasks;
using Forms = System.Windows.Forms;

namespace CodexPacer.Windows;

internal static class TrayMenu
{
    internal static Forms.ContextMenuStrip Create(UiText ui, bool taskbar, bool open, bool canMarkRead,
        Action toggle, Action reveal, Func<Task> markRead, Func<Task> refresh, Action settings, Action quit)
    {
        var menu = new Forms.ContextMenuStrip();
        if (taskbar)
        {
            menu.Items.Add(ui.Text(open ? "menu_bar.close_panel" : "menu_bar.open_panel"), null, (_, _) => toggle());
            menu.Items.Add(ui.Text("activity.mark_all_read"), null, async (_, _) => await markRead()).Enabled = canMarkRead;
            menu.Items.Add(new Forms.ToolStripSeparator());
            menu.Items.Add(ui.Text("common.refresh"), null, async (_, _) => await refresh());
            menu.Items.Add(ui.Text("common.settings_menu"), null, (_, _) => settings());
            menu.Items.Add(new Forms.ToolStripSeparator());
        }
        else
        {
            menu.Items.Add(ui.Text("windows.show_island"), null, (_, _) => reveal());
            menu.Items.Add(ui.Text("common.settings"), null, (_, _) => settings());
        }
        menu.Items.Add(ui.Text("common.quit"), null, (_, _) => quit());
        return menu;
    }
}
