using System;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;

// An independent opaque app window, with no task data or keyboard logging.
internal static class FullscreenFixture
{
    internal static int Run(bool ordinary = false)
    {
        var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        int result = 1;
        app.Startup += async (_, _) =>
        {
            Window? window = null;
            using var topology = new WindowsDisplayTopology(action => app.Dispatcher.BeginInvoke(action));
            try
            {
                var display = topology.Current.FirstOrDefault(value => value.Primary) ?? throw new InvalidOperationException("No QA display");
                var screen = display.Work;
                int w = (screen.Right - screen.Left) / 2, h = (screen.Bottom - screen.Top) / 2;
                var bounds = ordinary ? new ScreenRectangle(screen.Left + w / 2, screen.Top + h / 2, screen.Left + w * 3 / 2, screen.Top + h * 3 / 2) : display.Bounds;
                window = new Window { WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize, Topmost = !ordinary,
                    ShowActivated = ordinary, ShowInTaskbar = true, Title = "Pacer display QA", Background = new SolidColorBrush(Color.FromRgb(34, 42, 54)),
                    Content = new TextBlock { Text = "Pacer display QA", Foreground = Brushes.White, FontSize = 28,
                        HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center } };
                int clicks = 0;
                TextBox? editor = null;
                window.PreviewMouseLeftButtonUp += (_, _) => clicks++;
                WindowRendering.Prepare(window); window.Show();
                IntPtr hwnd = new WindowInteropHelper(window).Handle;
                long style = GetWindowLongPtr(hwnd, -20).ToInt64();
                if (!ordinary) SetWindowLongPtr(hwnd, -20, new IntPtr((style | 0x08000000L | 0x40000L) & ~0x80L));
                void Place()
                {
                    NativeWindowBounds.ApplyPixels(window, new(bounds.Left, bounds.Top, bounds.Right - bounds.Left, bounds.Bottom - bounds.Top));
                    if (!ordinary) _ = NativeWindowBounds.RaiseWithoutActivation(window);
                }
                Place(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
                Console.WriteLine(JsonSerializer.Serialize(new { type = "ready", handle = hwnd.ToInt64() }));
                // Console.In can do a synchronous pipe read even from ReadLineAsync.
                // The owned window must keep dispatching native mouse and activation messages between commands.
                while (await Task.Run(Console.ReadLine) is string line)
                {
                    if (line.Length > 2048) throw new InvalidOperationException("Oversized QA command");
                    using var data = JsonDocument.Parse(line);
                    string command = data.RootElement.GetProperty("command").GetString()!;
                    if (command == "quit") break;
                    if (command == "hide") window.Hide();
                    else if (command == "minimize") window.WindowState = WindowState.Minimized;
                    else if (ordinary && command == "activate") { window.Topmost = true; window.Activate(); }
                    else if (ordinary && command == "ordinary") window.Topmost = false;
                    else if (ordinary && command == "editor")
                    {
                        editor = new TextBox { FontSize = 24, Margin = new Thickness(6) };
                        window.Content = editor;
                    }
                    else if (editor != null && command == "checkEditor")
                    {
                        // Only return whether the fixed test marker was received.
                        bool matches = editor.IsKeyboardFocused && editor.Text == data.RootElement.GetProperty("expected").GetString();
                        Console.WriteLine(JsonSerializer.Serialize(new { type = "ack", matches }));
                        continue;
                    }
                    else if (ordinary && command == "clicks")
                    {
                        Console.WriteLine(JsonSerializer.Serialize(new { type = "ack", clicks }));
                        continue;
                    }
                    else if (command is "show" or "bounds")
                    {
                        if (command == "bounds")
                        {
                            var p = data.RootElement;
                            var next = new ScreenRectangle(p.GetProperty("left").GetInt32(), p.GetProperty("top").GetInt32(), p.GetProperty("right").GetInt32(), p.GetProperty("bottom").GetInt32());
                            if (!next.Valid || !display.Bounds.Contains(next)) throw new InvalidOperationException("QA bounds exceed the synthetic display");
                            bounds = next;
                        }
                        window.WindowState = WindowState.Normal; window.Show(); Place();
                    }
                    else throw new InvalidOperationException("Unknown QA command");
                    await Dispatcher.Yield(DispatcherPriority.ContextIdle);
                    Console.WriteLine("{\"type\":\"ack\"}");
                }
                result = 0;
            }
            catch (Exception error) { Console.Error.WriteLine("Fullscreen QA failed: " + error.GetType().Name); }
            finally { window?.Close(); app.Shutdown(); }
        };
        app.Run(); return result;
    }
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern IntPtr GetWindowLongPtr(IntPtr hwnd, int index);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static extern IntPtr SetWindowLongPtr(IntPtr hwnd, int index, IntPtr value);
}
