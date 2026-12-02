using System;
using System.Linq;
using System.Windows;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;

namespace CodexPacer.Windows;

internal sealed class GuideWindow : Window
{
    private readonly UiText ui;
    private readonly GuideContent body;
    private readonly GuideCatalog catalog;
    private readonly Grid root = new();
    private readonly DockPanel footer = new() { LastChildFill = false, Margin = new Thickness(20, 12, 20, 12) };
    private readonly StackPanel actions = new() { Orientation = Orientation.Horizontal };
    private readonly StackPanel dots = new() { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
    private readonly ScrollViewer scroller = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
    private readonly bool welcome;
    private readonly bool? darkOverride;
    private readonly ISystemAppearanceSource appearance;
    private readonly bool ownsAppearance;
    private readonly HighContrastScope semanticPaint;
    private DecorativeImage? outgoing;
    private bool closed;
    private int step;
    internal FrameworkElement ClientContent => root;
    internal bool IsWelcome => welcome;
    internal GuideWindow(UiText ui, GuideContent body, GuideCatalog catalog, bool? darkOverride = null, ISystemAppearanceSource? appearanceSource = null)
    {
        this.ui = ui; this.body = body; this.catalog = catalog; welcome = catalog.Page == "welcome";
        this.darkOverride = darkOverride;
        appearance = appearanceSource ?? new SystemAppearanceSource(action => Dispatcher.BeginInvoke(action)); ownsAppearance = appearanceSource == null;
        semanticPaint = new(this);
        WindowRendering.Prepare(this); FontFamily = PacerFonts.Interface; Language = PacerFonts.RenderingLanguage(ui);
        Title = ui.Text(welcome ? "welcome.window_title" : "whats_new.window_title");
        WindowStartupLocation = WindowStartupLocation.CenterScreen; ResizeMode = ResizeMode.NoResize;
        if (welcome) { root.Width = 720; SizeToContent = SizeToContent.WidthAndHeight; }
        else { Width = 480 + 2 * SystemParameters.FixedFrameVerticalBorderWidth; SizeToContent = SizeToContent.Height; }
        Resources.MergedDictionaries.Add(new ResourceDictionary { Source = new Uri("/CodexPacer;component/SettingsStyles.xaml", UriKind.Relative) });
        ApplyAppearance(); SetResourceReference(BackgroundProperty, "SettingsBackground");
        root.SetResourceReference(Panel.BackgroundProperty, "SettingsBackground");
        foreach (var height in new[] { GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto, GridLength.Auto }) root.RowDefinitions.Add(new RowDefinition { Height = height });
        if (!welcome)
        {
            var header = new StackPanel { Margin = new Thickness(40, 36, 40, 0) };
            header.Children.Add(new DecorativeImage { Width = 72, Height = 72, Stretch = Stretch.Uniform,
                Source = BitmapFrame.Create(new Uri(System.IO.Path.Combine(AppContext.BaseDirectory, "Assets/Pacer.ico"))) });
            string version = catalog.Releases.FirstOrDefault()?.Version ?? "";
            var heading = new TextBlock { Text = ui.Text("main.whats_new.title").Replace("%@", version, StringComparison.Ordinal),
                FontSize = 24, FontWeight = FontWeights.Bold, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 8, 0, 0) };
            heading.SetResourceReference(TextBlock.ForegroundProperty, "SettingsPrimary"); header.Children.Add(heading); root.Children.Add(header);
        }
        body.Margin = welcome ? new Thickness(32, 0, 32, 8) : new Thickness(40, 26, 40, 8);
        scroller.Content = body;
        GuideContent.Identify(scroller, "guide.highlights", ui.Text(welcome ? "main.welcome.title" : "whats_new.title"));
        var divider = new Border { Height = 1 }; divider.SetResourceReference(Border.BackgroundProperty, "SettingsSeparator");
        DockPanel.SetDock(dots, Dock.Left); DockPanel.SetDock(actions, Dock.Right); footer.Children.Add(dots); footer.Children.Add(actions);
        Grid.SetRow(scroller, 1); root.Children.Add(scroller); Grid.SetRow(divider, 2); root.Children.Add(divider); Grid.SetRow(footer, 3); root.Children.Add(footer); Content = root;
        if (welcome) { body.WelcomeChanging += FadePage; root.Height = 560; divider.Visibility = Visibility.Collapsed; footer.Margin = new Thickness(28, 12, 28, 20); ShowStep(); }
        else
        {
            body.Releases(catalog.Releases, large: true);
            // One wide Continue, then Release Notes as a quiet link under it, as on the Mac.
            divider.Visibility = Visibility.Collapsed; footer.Margin = new Thickness(40, 6, 40, 22);
            AddButton("whats_new.done", "guide.done", Close, true);
            var done = (Button)actions.Children[0]; done.MinHeight = 34; done.HorizontalAlignment = HorizontalAlignment.Stretch;
            // Until the note's Codex steps are done, closing reads as putting them off.
            // The step's own button stays the prominent one meanwhile.
            body.CodexSetupChanged += finished =>
            {
                string label = ui.Text(finished ? "whats_new.done" : "whats_new.codex_setup.later");
                done.Content = label; System.Windows.Automation.AutomationProperties.SetName(done, label);
                if (finished) done.Style = (Style)FindResource("SettingsProminentButton"); else done.ClearValue(StyleProperty);
            };
            DockPanel.SetDock(actions, Dock.Top); actions.HorizontalAlignment = HorizontalAlignment.Stretch; actions.Orientation = Orientation.Vertical;
            var notes = CreateButton("whats_new.release_notes", "guide.releaseNotes", body.OpenReleaseNotes);
            notes.Style = (Style)FindResource("SettingsLink"); notes.Content = ui.Text("whats_new.release_notes") + " ↗"; notes.FontSize = 12;
            notes.SetResourceReference(ForegroundProperty, "SettingsSecondary"); notes.HorizontalAlignment = HorizontalAlignment.Center; notes.Margin = new Thickness(0, 12, 0, 0);
            actions.Children.Add(notes);
        }
        Loaded += (_, _) => { Fit(); FocusDefault(); AnnouncePage(); };
        DpiChanged += (_, _) => Fit(); LocationChanged += (_, _) => { if (IsLoaded) Fit(); };
        KeyDown += (_, args) => { if (args.Key == Key.Escape && Keyboard.Modifiers == ModifierKeys.None) { Close(); args.Handled = true; } };
        appearance.Changed += AppearanceChanged; body.LookChanged += AppearanceChanged;
        StateChanged += (_, _) => UpdateMotion();
        IsVisibleChanged += (_, _) => { body.IsEnabled = footer.IsEnabled = IsVisible && !closed; UpdateMotion(); };
        Loaded += (_, _) => ApplyAppearance();
        Closed += (_, _) =>
        {
            closed = true; body.WelcomeChanging -= FadePage; UpdateMotion(); IsEnabled = false; appearance.Changed -= AppearanceChanged; body.LookChanged -= AppearanceChanged;
            semanticPaint.Dispose(); if (ownsAppearance) appearance.Dispose();
        };
    }
    private void AppearanceChanged() => Dispatcher.InvokeAsync(() => { if (!closed) ApplyAppearance(); });
    protected override AutomationPeer OnCreateAutomationPeer() => new VisibleWindowAutomationPeer(this);
    private void ApplyAppearance()
    {
        var system = appearance.Current; var state = system with { Dark = AccentPalette.Dark(body.Preferences.AppTheme, system.Dark) };
        DesktopAppearance.Apply(this, state);
        SettingsPalette.Apply(Resources, darkOverride ?? state.Dark, true, state, main: true, AccentPalette.Controls(body.Preferences.AccentColor, ownsAppearance && darkOverride == null)); semanticPaint.Apply(state);
        UpdateMotion();
    }
    private bool Animations => welcome && !closed && IsVisible && WindowState != WindowState.Minimized && appearance.Current.Animations;
    private void UpdateMotion()
    {
        if (!welcome) return;
        body.SetWelcomeMotion(Animations, darkOverride ?? AccentPalette.Dark(body.Preferences.AppTheme, appearance.Current.Dark));
        if (!Animations) EndPageTransition();
    }

    private void EndPageTransition()
    {
        scroller.BeginAnimation(OpacityProperty, null);
        scroller.Opacity = 1;
        if (outgoing == null) return;
        outgoing.BeginAnimation(OpacityProperty, null);
        root.Children.Remove(outgoing); outgoing = null;
    }

    private void FadePage()
    {
        EndPageTransition();
        if (!Animations || scroller.ActualWidth <= 0 || scroller.ActualHeight <= 0) return;
        var dpi = VisualTreeHelper.GetDpi(scroller);
        var bitmap = new RenderTargetBitmap((int)Math.Ceiling(scroller.ActualWidth * dpi.DpiScaleX),
            (int)Math.Ceiling(scroller.ActualHeight * dpi.DpiScaleY), dpi.PixelsPerInchX, dpi.PixelsPerInchY, PixelFormats.Pbgra32);
        bitmap.Render(scroller); bitmap.Freeze();
        var picture = new DecorativeImage { Source = bitmap, IsHitTestVisible = false, Stretch = Stretch.Fill };
        outgoing = picture; Grid.SetRow(picture, Grid.GetRow(scroller)); root.Children.Add(picture);
        var fadeOutTime = TimeSpan.FromSeconds(0.16);
        var fadeOut = new DoubleAnimation(1, 0, fadeOutTime) { EasingFunction = new SineEase { EasingMode = EasingMode.EaseIn } };
        fadeOut.Completed += (_, _) =>
        {
            if (outgoing != picture) return;
            root.Children.Remove(picture); outgoing = null;
        };
        picture.BeginAnimation(OpacityProperty, fadeOut);
        scroller.Opacity = 0;
        scroller.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, TimeSpan.FromSeconds(0.24))
        {
            BeginTime = fadeOutTime, EasingFunction = new SineEase { EasingMode = EasingMode.EaseOut }, FillBehavior = FillBehavior.HoldEnd
        });
    }

    private void AnnouncePage()
    {
        if (welcome && IsLoaded) UIElementAutomationPeer.CreatePeerForElement(scroller)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    }

    private Button CreateButton(string key, string id, Action action, bool primary = false)
    {
        var button = new Button { Content = ui.Text(key), IsDefault = primary, Padding = new Thickness(12, 4, 12, 4) };
        // The default action is the prominent one, as on the Mac guide.
        if (primary) button.Style = (Style)FindResource("SettingsProminentButton");
        GuideContent.Identify(button, id, ui.Text(key)); button.Click += (_, _) => action(); return button;
    }
    private void AddButton(string key, string id, Action action, bool primary = false)
    {
        var button = CreateButton(key, id, action, primary); button.Margin = new Thickness(actions.Children.Count == 0 ? 0 : 10, 0, 0, 0); actions.Children.Add(button);
    }
    private void ShowStep()
    {
        FadePage();
        foreach (UIElement child in actions.Children) PageAccessibility.Retire(child);
        body.WelcomeStep(step); actions.Children.Clear(); dots.Children.Clear();
        string name = StepName(step);
        GuideContent.Identify(scroller, "guide.highlights", name);
        // Capsule dots: the current page is the long one, as on the Mac.
        for (int i = 0; i < GuideContent.WelcomePages.Length; i++)
        {
            var dot = new System.Windows.Shapes.Rectangle { Width = i == step ? 16 : 6, Height = 6, RadiusX = 3, RadiusY = 3, Margin = new Thickness(0, 0, 6, 0), Opacity = i == step ? 0.75 : 0.18, VerticalAlignment = VerticalAlignment.Center };
            dot.SetResourceReference(System.Windows.Shapes.Shape.FillProperty, "SettingsPrimary"); dots.Children.Add(dot);
        }
        GuideContent.Identify(dots, "welcome.progress", name); System.Windows.Automation.AutomationProperties.SetLiveSetting(dots, System.Windows.Automation.AutomationLiveSetting.Polite);
        bool last = step == GuideContent.WelcomePages.Length - 1;
        if (step > 0) AddButton("welcome.back", "welcome.back", () => { step--; ShowStep(); FocusDefault(); });
        if (last) AddButton("welcome.done", "guide.done", Close, true);
        else AddButton("main.welcome.continue", "welcome.next", () => { step++; ShowStep(); FocusDefault(); }, true);
        foreach (var item in actions.Children) if (item is Button button) button.MinHeight = 32;
        System.Windows.Automation.AutomationProperties.SetLiveSetting(scroller, System.Windows.Automation.AutomationLiveSetting.Polite);
        System.Windows.Automation.AutomationProperties.SetHelpText(dots, catalog.Steps.ElementAtOrDefault(step) ?? "");
        scroller.ScrollToTop(); AnnouncePage();
    }
    /// A page's accessible name is its own title.
    internal string StepName(int index) => ui.Text(GuideContent.WelcomePages[Math.Clamp(index, 0, GuideContent.WelcomePages.Length - 1)]);
    internal int Step => step;
    private void FocusDefault() { foreach (var item in actions.Children) if (item is Button { IsDefault: true } button) { button.Focus(); break; } }
    private void Fit()
    {
        if (!IsLoaded) return;
        var screen = System.Windows.Forms.Screen.FromHandle(new WindowInteropHelper(this).Handle);
        double work = screen.WorkingArea.Height / VisualTreeHelper.GetDpi(this).DpiScaleY;
        double chrome = Math.Max(0, ActualHeight - root.ActualHeight);
        double maximum = GuideSession.MaximumNoteHeight(work, chrome);
        if (welcome) root.Height = Math.Min(560, maximum);
        else
        {
            body.Measure(new Size(400, double.PositiveInfinity));
            double natural = body.DesiredSize.Height + body.Margin.Top + body.Margin.Bottom + root.Children[0].DesiredSize.Height + 1 + footer.DesiredSize.Height;
            root.Height = Math.Min(natural, maximum);
        }
    }
}
